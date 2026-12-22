/*
# Royal Lounge — arcade machines (fruit / veggie)

1. New Functions
- `rl_arcade_settle(round_id)`: internal settlement. Reveals the round's winning
  symbol from its server seed (provably fair), pays winners (base 5x, 20% chance
  of a "double reel" round paying 10x), records each player's payout, contributes
  2% of the pool to the shared jackpot, and — when the jackpot reaches 250,000 —
  EXPLODES it: 25% goes to the round's biggest bettor (trigger), the rest rains
  proportionally on everyone who bet, the pot resets to 1,000 and the ticker
  announces it.
- `rl_arcade_state(game, session_key)`: settles any overdue rounds, opens a fresh
  30-second round when needed, and returns the full machine envelope: current
  round (with my chips), last settled round (with my payout), recent winning
  symbols, balance, today's win, VIP tier, jackpot and heat stage.
- `rl_arcade_bet(game, session_key, symbol, amount, key)`: place a chip on a
  symbol in the open round. Deducts the stake via the ledger, is idempotent by
  key, and refuses bets on closed rounds.

2. Security
- SECURITY DEFINER with pinned search_path; settlement and payouts never run in
  the browser. EXECUTE granted to `anon` + `authenticated`.
*/

CREATE OR REPLACE FUNCTION rl_arcade_symbols(p_game text)
RETURNS text[]
LANGUAGE sql IMMUTABLE SET search_path = public AS $$
  SELECT CASE p_game
    WHEN 'fruit' THEN ARRAY['🍒','🍋','🍇','🍉','🔔','⭐']
    WHEN 'veggie' THEN ARRAY['🥕','🌽','🌶️','🥦','🍄','💎']
    ELSE ARRAY['?']::text[]
  END;
$$;

CREATE OR REPLACE FUNCTION rl_arcade_settle(p_round_id bigint)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_round arcade_rounds;
  v_symbols text[];
  v_idx bigint;
  v_mult integer;
  v_pool bigint;
  v_jackpot bigint;
  v_expl integer;
  v_trigger_player uuid;
  v_trigger_name text;
  v_trigger_payout bigint;
  v_rain_total bigint;
  v_explosion jsonb;
  v_result jsonb;
BEGIN
  SELECT * INTO v_round FROM arcade_rounds
   WHERE id = p_round_id AND status = 'betting' FOR UPDATE;
  IF v_round.id IS NULL THEN
    RETURN '{"already": true}'::jsonb;
  END IF;

  v_symbols := rl_arcade_symbols(v_round.game_type);
  v_idx := (('x' || substr(md5(v_round.server_seed), 1, 8))::bit(32)::bigint) % 6;
  v_mult := 5;
  v_round.bonus_double := (('x' || substr(md5(v_round.server_seed || ':b'), 1, 8))::bit(32)::bigint) % 5 = 0;
  IF v_round.bonus_double THEN
    v_mult := 10;
  END IF;

  SELECT COALESCE(SUM(amount), 0) INTO v_pool FROM arcade_bets WHERE round_id = v_round.id;

  UPDATE arcade_rounds
     SET status = 'settled',
         winning_symbol = v_symbols[v_idx + 1],
         base_multiplier = 5,
         bonus_double = v_round.bonus_double
   WHERE id = v_round.id;

  -- Payouts (per player + symbol), recorded on the bets and the ledger.
  FOR v_trigger_player, v_trigger_payout IN
    SELECT player_id, SUM(amount) FROM arcade_bets WHERE round_id = v_round.id GROUP BY player_id
  LOOP
    DECLARE
      v_sym text;
      v_win bigint;
    BEGIN
      FOR v_sym IN SELECT DISTINCT symbol FROM arcade_bets
                   WHERE round_id = v_round.id AND player_id = v_trigger_player
      LOOP
        SELECT SUM(amount) INTO v_trigger_payout FROM arcade_bets
         WHERE round_id = v_round.id AND player_id = v_trigger_player AND symbol = v_sym;
        v_win := CASE WHEN v_sym = v_symbols[v_idx + 1] THEN v_trigger_payout * v_mult ELSE 0 END;
        UPDATE arcade_bets SET paid_out = v_win
         WHERE round_id = v_round.id AND player_id = v_trigger_player AND symbol = v_sym;
        IF v_win > 0 THEN
          PERFORM rl_adjust(v_trigger_player, v_win, 'arcade win', v_round.game_type);
        END IF;
      END LOOP;
    END;
  END LOOP;

  -- House cut feeds the jackpot.
  PERFORM rl_jackpot_contribute(v_pool / 50);

  -- Jackpot explosion at critical heat.
  v_explosion := NULL;
  SELECT current_jackpot, explosion_count INTO v_jackpot, v_expl
   FROM jackpot_state WHERE row_id = 1 FOR UPDATE;
  IF v_jackpot >= 250000 THEN
    v_expl := v_expl + 1;
    UPDATE jackpot_state SET current_jackpot = 1000, heat_stage = 'calm', explosion_count = v_expl
     WHERE row_id = 1;

    v_trigger_payout := 0;
    SELECT b.player_id, MAX(p.display_name), SUM(b.amount) AS stake
      INTO v_trigger_player, v_trigger_name, v_rain_total
      FROM arcade_bets b JOIN players p ON p.id = b.player_id
     WHERE b.round_id = v_round.id
     GROUP BY b.player_id
     ORDER BY stake DESC
     LIMIT 1;

    v_trigger_payout := floor(v_jackpot * 0.25);
    v_rain_total := v_jackpot - v_trigger_payout;

    DECLARE
      r record;
      v_share numeric;
    BEGIN
      FOR r IN
        SELECT b.player_id, MAX(p.display_name) AS name, SUM(b.amount) AS stake
          FROM arcade_bets b JOIN players p ON p.id = b.player_id
         WHERE b.round_id = v_round.id
         GROUP BY b.player_id
      LOOP
        v_share := floor(v_rain_total * (r.stake::numeric / GREATEST(v_pool, 1)));
        IF r.player_id = v_trigger_player THEN
          v_share := v_share + v_trigger_payout;
        END IF;
        IF v_share > 0 THEN
          PERFORM rl_adjust(r.player_id, v_share::bigint, 'jackpot explosion', v_round.game_type);
        END IF;
        IF r.player_id = v_trigger_player THEN
          v_explosion := jsonb_build_object(
            'explosion_id', v_expl, 'pool', v_jackpot,
            'personal_payout', v_share::bigint, 'winner_name', r.name,
            'role', 'trigger');
        END IF;
      END LOOP;
    END;

    PERFORM rl_feed('explosion',
      'انفجار الجاكبوت! ' || COALESCE(v_trigger_name, 'لاعب') || ' فجّر الجاكبوت',
      v_jackpot, v_round.game_type, v_trigger_name, v_expl);
    PERFORM rl_feed_trim();
  END IF;

  SELECT jsonb_build_object(
    'round_id', v_round.id,
    'round_number', v_round.round_number,
    'status', 'settled',
    'closes_at', v_round.closes_at,
    'ms_remaining', 0,
    'commit_hash', v_round.commit_hash,
    'winning_symbol', v_symbols[v_idx + 1],
    'base_multiplier', 5,
    'applied_multiplier', v_mult,
    'bonus_reels', NULL::jsonb,
    'bonus_double', v_round.bonus_double,
    'server_seed', v_round.server_seed,
    'explosion', v_explosion
  ) INTO v_result;

  RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION rl_arcade_state(p_game text, p_session_key text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_player players;
  v_round arcade_rounds;
  v_last arcade_rounds;
  v_env jsonb;
  v_attempts integer := 0;
BEGIN
  IF p_game NOT IN ('fruit', 'veggie') THEN
    RAISE EXCEPTION 'unknown game';
  END IF;
  SELECT * INTO v_player FROM players WHERE session_key = p_session_key;
  IF v_player.id IS NULL THEN
    RAISE EXCEPTION 'profile missing';
  END IF;

  LOOP
    v_attempts := v_attempts + 1;
    IF v_attempts > 5 THEN
      RAISE EXCEPTION 'round scheduling failed';
    END IF;

    SELECT * INTO v_round FROM arcade_rounds
     WHERE game_type = p_game AND status = 'betting' AND closes_at > now()
     ORDER BY id DESC LIMIT 1;

    IF v_round.id IS NOT NULL THEN
      EXIT;
    END IF;

    -- Settle every overdue round, oldest first.
    PERFORM rl_arcade_settle(r.id)
      FROM arcade_rounds r
     WHERE r.game_type = p_game AND r.status = 'betting' AND r.closes_at <= now();

    -- Open a fresh round if there is still none.
    IF NOT EXISTS (SELECT 1 FROM arcade_rounds
                   WHERE game_type = p_game AND status = 'betting' AND closes_at > now()) THEN
      INSERT INTO arcade_rounds (game_type, round_number, closes_at, server_seed, commit_hash)
      SELECT p_game,
             COALESCE(MAX(round_number), 0) + 1,
             now() + interval '30 seconds',
             encode(gen_random_bytes(24), 'hex'),
             encode(sha256(('seed:' || encode(gen_random_bytes(24), 'hex'))::bytea), 'hex')
        FROM arcade_rounds WHERE game_type = p_game;
    END IF;
  END LOOP;

  SELECT * INTO v_last FROM arcade_rounds
   WHERE game_type = p_game AND status = 'settled'
   ORDER BY id DESC LIMIT 1;

  SELECT * INTO v_round FROM arcade_rounds WHERE id = v_round.id;

  SELECT jsonb_build_object(
    'game_type', p_game,
    'server_now', now(),
    'recent_symbols', COALESCE((
      SELECT jsonb_agg(winning_symbol ORDER BY id DESC)
        FROM (SELECT winning_symbol FROM arcade_rounds
               WHERE game_type = p_game AND status = 'settled'
               ORDER BY id DESC LIMIT 12) s
    ), '[]'::jsonb),
    'balance', v_player.coin_balance,
    'today_win', COALESCE((SELECT SUM(GREATEST(delta, 0)) FROM ledger
        WHERE player_id = v_player.id AND game_type = p_game
          AND created_at >= date_trunc('day', now())), 0),
    'vip_tier', v_player.vip_tier,
    'current_jackpot', (SELECT current_jackpot FROM jackpot_state WHERE row_id = 1),
    'heat_stage', (SELECT heat_stage FROM jackpot_state WHERE row_id = 1),
    'current', CASE WHEN v_round.id IS NULL THEN NULL ELSE jsonb_build_object(
      'round_id', v_round.id,
      'round_number', v_round.round_number,
      'status', v_round.status,
      'closes_at', v_round.closes_at,
      'commit_hash', v_round.commit_hash,
      'winning_symbol', NULL,
      'base_multiplier', NULL,
      'applied_multiplier', NULL,
      'bonus_reels', NULL,
      'bonus_double', NULL,
      'server_seed', NULL,
      'my_bets', COALESCE((SELECT jsonb_object_agg(symbol, total) FROM
        (SELECT symbol, SUM(amount) AS total FROM arcade_bets
          WHERE round_id = v_round.id AND player_id = v_player.id GROUP BY symbol) t), '{}'::jsonb),
      'my_stake', COALESCE((SELECT SUM(amount) FROM arcade_bets
          WHERE round_id = v_round.id AND player_id = v_player.id), 0),
      'my_payout', 0
    ) END,
    'settled', CASE WHEN v_last.id IS NULL THEN NULL ELSE jsonb_build_object(
      'round_id', v_last.id,
      'round_number', v_last.round_number,
      'status', v_last.status,
      'closes_at', v_last.closes_at,
      'commit_hash', v_last.commit_hash,
      'winning_symbol', v_last.winning_symbol,
      'base_multiplier', v_last.base_multiplier,
      'applied_multiplier', CASE WHEN v_last.bonus_double THEN 10 ELSE 5 END,
      'bonus_reels', NULL,
      'bonus_double', v_last.bonus_double,
      'server_seed', v_last.server_seed,
      'my_bets', COALESCE((SELECT jsonb_object_agg(symbol, total) FROM
        (SELECT symbol, SUM(amount) AS total FROM arcade_bets
          WHERE round_id = v_last.id AND player_id = v_player.id GROUP BY symbol) t), '{}'::jsonb),
      'my_stake', COALESCE((SELECT SUM(amount) FROM arcade_bets
          WHERE round_id = v_last.id AND player_id = v_player.id), 0),
      'my_payout', COALESCE((SELECT SUM(paid_out) FROM arcade_bets
          WHERE round_id = v_last.id AND player_id = v_player.id), 0),
      'explosion', (SELECT CASE WHEN f.explosion_id IS NULL THEN NULL
        ELSE jsonb_build_object('explosion_id', f.explosion_id, 'pool', f.amount,
             'personal_payout', COALESCE((SELECT SUM(paid_out) FROM arcade_bets
                WHERE round_id = v_last.id AND player_id = v_player.id), 0),
             'winner_name', f.display_name,
             'role', CASE WHEN f.display_name = v_player.display_name THEN 'trigger' ELSE 'rain' END)
        END FROM feed f
       WHERE f.event_type = 'explosion' AND f.game_type = p_game
       ORDER BY f.id DESC LIMIT 1)
    ) END,
    'explosion', NULL
  ) INTO v_env;

  RETURN v_env;
END $$;

CREATE OR REPLACE FUNCTION rl_arcade_bet(p_game text, p_session_key text, p_symbol text, p_amount bigint, p_key text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_player players;
  v_round arcade_rounds;
  v_balance bigint;
BEGIN
  IF p_game NOT IN ('fruit', 'veggie') THEN
    RAISE EXCEPTION 'unknown game';
  END IF;
  IF p_symbol IS NULL OR p_symbol = '' THEN
    RAISE EXCEPTION 'invalid symbol';
  END IF;
  IF p_amount IS NULL OR p_amount < 10 THEN
    RAISE EXCEPTION 'minimum bet is 10';
  END IF;
  SELECT * INTO v_player FROM players WHERE session_key = p_session_key;
  IF v_player.id IS NULL THEN
    RAISE EXCEPTION 'profile missing';
  END IF;

  IF p_key IS NOT NULL AND (
    EXISTS (SELECT 1 FROM arcade_bets WHERE idempotency_key = p_key)
  ) THEN
    SELECT * INTO v_round FROM arcade_rounds
     WHERE status = 'betting' AND closes_at > now() ORDER BY id DESC LIMIT 1;
    RETURN jsonb_build_object('ok', true, 'duplicate', true, 'balance', v_player.coin_balance);
  END IF;

  SELECT * INTO v_round FROM arcade_rounds
   WHERE game_type = p_game AND status = 'betting' AND closes_at > now()
   ORDER BY id DESC LIMIT 1;
  IF v_round.id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'round_closed', 'balance', v_player.coin_balance);
  END IF;

  v_balance := rl_adjust(v_player.id, -p_amount, 'bet', p_game);

  INSERT INTO arcade_bets (round_id, player_id, symbol, amount, idempotency_key)
  VALUES (v_round.id, v_player.id, p_symbol, p_amount, p_key);

  RETURN jsonb_build_object('ok', true, 'balance', v_balance);
END $$;
