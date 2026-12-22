/*
# Royal Lounge — qualify pgcrypto calls with the extensions schema

1. Modified Functions
- Every function that called `gen_random_bytes` / `sha256` / `gen_random_uuid`
  now uses the qualified form `extensions.gen_random_bytes` /
  `extensions.sha256` / `extensions.gen_random_uuid`, because the pgcrypto
  extension is installed in the `extensions` schema and the functions pin
  `search_path = public` for safety.

2. Notes
- Behavior is unchanged; this only fixes lookup inside the pinned search path.
*/

CREATE OR REPLACE FUNCTION rl_adjust(
  p_player uuid,
  p_delta bigint,
  p_reason text,
  p_game text DEFAULT NULL
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_balance bigint;
BEGIN
  IF p_reason = 'bet' THEN
    UPDATE players
       SET coin_balance = coin_balance + p_delta,
           lifetime_wagered = lifetime_wagered - p_delta
     WHERE id = p_player AND coin_balance + p_delta >= 0
    RETURNING coin_balance INTO v_balance;
  ELSE
    UPDATE players
       SET coin_balance = coin_balance + p_delta
     WHERE id = p_player AND coin_balance + p_delta >= 0
    RETURNING coin_balance INTO v_balance;
  END IF;

  IF v_balance IS NULL THEN
    RAISE EXCEPTION 'insufficient coins or player not found';
  END IF;

  INSERT INTO ledger (player_id, delta, reason, game_type)
  VALUES (p_player, p_delta, p_reason, p_game);

  RETURN v_balance;
END $$;

CREATE OR REPLACE FUNCTION rl_bootstrap(p_session_key text, p_name text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_player players;
  v_new_balance bigint;
BEGIN
  IF p_session_key IS NULL OR length(p_session_key) < 8 OR length(p_session_key) > 80 THEN
    RAISE EXCEPTION 'invalid session key';
  END IF;

  INSERT INTO players (session_key, display_name)
  VALUES (p_session_key, left(trim(COALESCE(NULLIF(trim(p_name), ''), 'ضيف')), 24))
  ON CONFLICT (session_key) DO NOTHING;

  SELECT * INTO v_player FROM players WHERE session_key = p_session_key;
  IF v_player.id IS NULL THEN
    RAISE EXCEPTION 'profile missing';
  END IF;

  IF (SELECT COUNT(*) FROM ledger WHERE player_id = v_player.id) = 0 THEN
    v_new_balance := rl_adjust(v_player.id, 1000, 'welcome');
    SELECT * INTO v_player FROM players WHERE id = v_player.id;
    PERFORM rl_feed('welcome', v_player.display_name || ' انضم إلى الصالة الملكية', 1000, NULL, v_player.display_name);
    PERFORM rl_feed_trim();
  END IF;

  RETURN rl_snapshot_payload(v_player);
END $$;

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
  v_winning text;
BEGIN
  SELECT * INTO v_round FROM arcade_rounds
   WHERE id = p_round_id AND status = 'betting' FOR UPDATE;
  IF v_round.id IS NULL THEN
    RETURN '{"already": true}'::jsonb;
  END IF;

  v_symbols := rl_arcade_symbols(v_round.game_type);
  v_idx := rl_rand_int(v_round.server_seed, '', 6);
  v_winning := v_symbols[v_idx + 1];
  v_round.bonus_double := rl_rand_int(v_round.server_seed, ':b', 5) = 0;
  v_mult := CASE WHEN v_round.bonus_double THEN 10 ELSE 5 END;

  SELECT COALESCE(SUM(amount), 0) INTO v_pool FROM arcade_bets WHERE round_id = v_round.id;

  UPDATE arcade_rounds
     SET status = 'settled',
         winning_symbol = v_winning,
         base_multiplier = 5,
         bonus_double = v_round.bonus_double
   WHERE id = v_round.id;

  FOR v_trigger_player, v_trigger_payout IN
    SELECT DISTINCT player_id, 0 FROM arcade_bets WHERE round_id = v_round.id
  LOOP
    DECLARE
      v_sym text;
      v_sym_total bigint;
      v_win bigint;
    BEGIN
      FOR v_sym IN SELECT DISTINCT symbol FROM arcade_bets
                   WHERE round_id = v_round.id AND player_id = v_trigger_player
      LOOP
        SELECT SUM(amount) INTO v_sym_total FROM arcade_bets
         WHERE round_id = v_round.id AND player_id = v_trigger_player AND symbol = v_sym;
        v_win := CASE WHEN v_sym = v_winning THEN v_sym_total * v_mult ELSE 0 END;
        UPDATE arcade_bets SET paid_out = v_win
         WHERE round_id = v_round.id AND player_id = v_trigger_player AND symbol = v_sym;
        IF v_win > 0 THEN
          PERFORM rl_adjust(v_trigger_player, v_win, 'arcade win', v_round.game_type);
        END IF;
      END LOOP;
    END;
  END LOOP;

  PERFORM rl_jackpot_contribute(v_pool / 50);

  v_explosion := NULL;
  SELECT current_jackpot, explosion_count INTO v_jackpot, v_expl
   FROM jackpot_state WHERE row_id = 1 FOR UPDATE;
  IF v_jackpot >= 250000 THEN
    v_expl := v_expl + 1;
    UPDATE jackpot_state SET current_jackpot = 1000, heat_stage = 'calm', explosion_count = v_expl
     WHERE row_id = 1;

    v_trigger_payout := floor(v_jackpot * 0.25);
    v_rain_total := v_jackpot - v_trigger_payout;

    SELECT b.player_id, MAX(p.display_name)
      INTO v_trigger_player, v_trigger_name
      FROM arcade_bets b JOIN players p ON p.id = b.player_id
     WHERE b.round_id = v_round.id
     GROUP BY b.player_id
     ORDER BY SUM(b.amount) DESC
     LIMIT 1;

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
    'winning_symbol', v_winning,
    'base_multiplier', 5,
    'applied_multiplier', v_mult,
    'bonus_reels', NULL::jsonb,
    'bonus_double', v_round.bonus_double,
    'server_seed', v_round.server_seed,
    'my_bets', '{}'::jsonb,
    'my_stake', 0,
    'my_payout', 0,
    'explosion', v_explosion
  ) INTO v_result;

  RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION rl_slots_spin(p_session_key text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_player players;
  v_seed text;
  r bigint; c bigint;
  v_reels text[];
  v_symbols text[] := ARRAY['🍒','🍋','🍇','🍉','🔔','⭐'];
  v_bet bigint := 10;
  v_mult integer := 0;
  v_payout bigint;
  v_balance bigint;
BEGIN
  SELECT * INTO v_player FROM players WHERE session_key = p_session_key;
  IF v_player.id IS NULL THEN
    RAISE EXCEPTION 'profile missing';
  END IF;

  v_seed := encode(extensions.gen_random_bytes(24), 'hex');

  FOR r IN 1..3 LOOP
    FOR c IN 1..3 LOOP
      v_reels[(r - 1) * 3 + c] :=
        v_symbols[(rl_rand_int(v_seed, ':r' || r || 'c' || c, 6) + 1)];
    END LOOP;
  END LOOP;

  IF v_reels[1] = v_reels[2] AND v_reels[2] = v_reels[3] THEN
    v_mult := 40;
  ELSIF v_reels[1] = v_reels[2] OR v_reels[2] = v_reels[3] THEN
    v_mult := 3;
  ELSIF v_reels[1] = '🍒' OR v_reels[2] = '🍒' OR v_reels[3] = '🍒' THEN
    v_mult := 2;
  END IF;

  v_payout := v_bet * v_mult;
  v_balance := rl_adjust(v_player.id, v_payout - v_bet, 'slots net', 'slots');

  PERFORM rl_jackpot_contribute(v_bet / 50);

  IF v_mult >= 10 THEN
    PERFORM rl_feed('big_win',
      v_player.display_name || ' فاز بـ ' || v_payout || ' عملة على السلوتس',
      v_payout, 'slots', v_player.display_name);
    PERFORM rl_feed_trim();
  END IF;

  RETURN jsonb_build_object(
    'reels', to_jsonb(v_reels[1:3]),
    'multiplier', v_mult,
    'payout', v_payout,
    'server_seed', v_seed,
    'commit_hash', encode(extensions.sha256(('seed:' || v_seed)::bytea), 'hex'),
    'balance', v_balance,
    'today_win', COALESCE((SELECT SUM(GREATEST(delta, 0)) FROM ledger
        WHERE player_id = v_player.id AND game_type = 'slots'
          AND created_at >= date_trunc('day', now())), 0),
    'vip_tier', v_player.vip_tier
  );
END $$;

CREATE OR REPLACE FUNCTION rl_roulette_spin(p_session_key text, p_bets jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_player players;
  v_seed text;
  v_number integer;
  v_stake bigint := 0;
  v_returned bigint := 0;
  v_balance bigint;
  b jsonb;
  v_kind text;
  v_amount bigint;
  v_num integer;
  v_val text;
  v_is_red boolean;
BEGIN
  SELECT * INTO v_player FROM players WHERE session_key = p_session_key;
  IF v_player.id IS NULL THEN
    RAISE EXCEPTION 'profile missing';
  END IF;
  IF jsonb_typeof(p_bets) <> 'array' OR jsonb_array_length(p_bets) = 0
     OR jsonb_array_length(p_bets) > 20 THEN
    RAISE EXCEPTION 'invalid bets';
  END IF;

  FOR b IN SELECT * FROM jsonb_array_elements(p_bets) LOOP
    v_amount := (b->>'amount')::bigint;
    IF v_amount IS NULL OR v_amount < 10 THEN
      RAISE EXCEPTION 'minimum bet is 10';
    END IF;
    v_stake := v_stake + v_amount;
  END LOOP;

  v_seed := encode(extensions.gen_random_bytes(24), 'hex');
  v_number := rl_rand_int(v_seed, ':wheel', 37)::integer;
  v_is_red := v_number IN (1,3,5,7,9,12,14,16,18,19,21,23,25,27,30,32,34,36);

  FOR b IN SELECT * FROM jsonb_array_elements(p_bets) LOOP
    v_kind := b->>'kind';
    v_amount := (b->>'amount')::bigint;
    v_num := (b->>'number')::integer;
    v_val := b->>'value';

    IF v_kind = 'straight' THEN
      IF v_num IS NULL OR v_num < 0 OR v_num > 36 THEN
        RAISE EXCEPTION 'invalid straight bet';
      END IF;
      IF v_number = v_num THEN v_returned := v_returned + v_amount * 36; END IF;
    ELSIF v_kind = 'color' THEN
      IF v_val NOT IN ('red','black') THEN RAISE EXCEPTION 'invalid color'; END IF;
      IF v_number <> 0 AND ((v_val = 'red') = v_is_red) THEN
        v_returned := v_returned + v_amount * 2;
      END IF;
    ELSIF v_kind = 'parity' THEN
      IF v_val NOT IN ('odd','even') THEN RAISE EXCEPTION 'invalid parity'; END IF;
      IF v_number <> 0 AND ((v_val = 'even') = (v_number % 2 = 0)) THEN
        v_returned := v_returned + v_amount * 2;
      END IF;
    ELSIF v_kind = 'half' THEN
      IF v_val NOT IN ('low','high') THEN RAISE EXCEPTION 'invalid half'; END IF;
      IF v_number <> 0 AND ((v_val = 'low') = (v_number <= 18)) THEN
        v_returned := v_returned + v_amount * 2;
      END IF;
    ELSIF v_kind = 'dozen' THEN
      IF v_val NOT IN ('1','2','3') THEN RAISE EXCEPTION 'invalid dozen'; END IF;
      IF v_number <> 0 AND ceil(v_number / 12.0)::text = v_val THEN
        v_returned := v_returned + v_amount * 3;
      END IF;
    ELSIF v_kind = 'column' THEN
      IF v_val NOT IN ('1','2','3') THEN RAISE EXCEPTION 'invalid column'; END IF;
      IF v_number <> 0 AND (v_number % 3 = 0 AND v_val = '3'
         OR v_number % 3 = 1 AND v_val = '1'
         OR v_number % 3 = 2 AND v_val = '2') THEN
        v_returned := v_returned + v_amount * 3;
      END IF;
    ELSE
      RAISE EXCEPTION 'unknown bet kind';
    END IF;
  END LOOP;

  v_balance := rl_adjust(v_player.id, v_returned - v_stake, 'roulette net', 'roulette');
  PERFORM rl_jackpot_contribute(v_stake / 50);

  IF v_returned >= v_stake * 10 AND v_returned > 0 THEN
    PERFORM rl_feed('big_win',
      v_player.display_name || ' فاز بـ ' || v_returned || ' عملة على الروليت',
      v_returned, 'roulette', v_player.display_name);
    PERFORM rl_feed_trim();
  END IF;

  RETURN jsonb_build_object(
    'number', v_number,
    'payout', v_returned,
    'stake', v_stake,
    'server_seed', v_seed,
    'commit_hash', encode(extensions.sha256(('seed:' || v_seed)::bytea), 'hex'),
    'balance', v_balance,
    'today_win', COALESCE((SELECT SUM(GREATEST(delta, 0)) FROM ledger
        WHERE player_id = v_player.id AND game_type = 'roulette'
          AND created_at >= date_trunc('day', now())), 0),
    'vip_tier', v_player.vip_tier
  );
END $$;

CREATE OR REPLACE FUNCTION rl_mines_start(p_session_key text, p_bet bigint, p_mines integer)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_player players;
  v_session mines_sessions;
  v_balance bigint;
  v_used integer[];
  i integer;
  v_tile integer;
  v_nonce text;
BEGIN
  SELECT * INTO v_player FROM players WHERE session_key = p_session_key;
  IF v_player.id IS NULL THEN
    RAISE EXCEPTION 'profile missing';
  END IF;

  SELECT * INTO v_session FROM mines_sessions
   WHERE player_id = v_player.id AND status = 'active'
   ORDER BY created_at DESC LIMIT 1;
  IF v_session.session_id IS NOT NULL THEN
    RETURN jsonb_build_object(
      'session_id', v_session.session_id, 'status', v_session.status,
      'bet', v_session.bet, 'mine_count', v_session.mine_count,
      'revealed', to_jsonb(v_session.revealed), 'mines', NULL,
      'fair_multiplier', rl_mines_multiplier(COALESCE(array_length(v_session.revealed, 1), 0), v_session.mine_count),
      'payout', 0, 'commit_hash', '', 'server_seed', NULL,
      'balance', v_player.coin_balance,
      'today_win', 0, 'vip_tier', v_player.vip_tier, 'resumed', true);
  END IF;

  IF p_bet IS NULL OR p_bet < 10 THEN RAISE EXCEPTION 'minimum bet is 10'; END IF;
  IF p_mines IS NULL OR p_mines < 1 OR p_mines > 24 THEN RAISE EXCEPTION 'mines 1..24'; END IF;

  v_nonce := encode(extensions.gen_random_bytes(8), 'hex');
  v_used := ARRAY[]::integer[];
  i := 0;
  WHILE coalesce(array_length(v_used, 1), 0) < p_mines LOOP
    i := i + 1;
    IF i > 500 THEN RAISE EXCEPTION 'shuffle failed'; END IF;
    v_tile := rl_rand_int(v_nonce, ':mine' || i, 25)::integer;
    IF NOT (v_tile = ANY (v_used)) THEN
      v_used := v_used || v_tile;
    END IF;
  END LOOP;

  v_balance := rl_adjust(v_player.id, -p_bet, 'bet', 'mines');

  INSERT INTO mines_sessions (player_id, bet, mine_count, mines)
  VALUES (v_player.id, p_bet, p_mines, v_used)
  RETURNING * INTO v_session;

  RETURN jsonb_build_object(
    'session_id', v_session.session_id, 'status', v_session.status,
    'bet', v_session.bet, 'mine_count', v_session.mine_count,
    'revealed', '[]'::jsonb, 'mines', NULL,
    'fair_multiplier', 1, 'payout', 0,
    'commit_hash', encode(extensions.sha256(('mines:' || v_session.session_id::text)::bytea), 'hex'),
    'server_seed', NULL,
    'balance', v_balance, 'today_win', 0, 'vip_tier', v_player.vip_tier);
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
  v_new_id bigint;
  v_seed text;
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

    PERFORM rl_arcade_settle(r.id)
      FROM arcade_rounds r
     WHERE r.game_type = p_game AND r.status = 'betting' AND r.closes_at <= now();

    IF NOT EXISTS (SELECT 1 FROM arcade_rounds
                   WHERE game_type = p_game AND status = 'betting' AND closes_at > now()) THEN
      v_seed := encode(extensions.gen_random_bytes(24), 'hex');
      INSERT INTO arcade_rounds (game_type, round_number, closes_at, server_seed, commit_hash)
      SELECT p_game,
             COALESCE(MAX(round_number), 0) + 1,
             now() + interval '30 seconds',
             v_seed,
             encode(extensions.sha256(('seed:' || v_seed)::bytea), 'hex')
        FROM arcade_rounds WHERE game_type = p_game
      RETURNING id INTO v_new_id;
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
