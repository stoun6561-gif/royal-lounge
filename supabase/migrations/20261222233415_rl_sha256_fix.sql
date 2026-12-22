/*
# Royal Lounge — qualify sha256 with pg_catalog

1. Modified Functions
- `rl_slots_spin`, `rl_roulette_spin`, `rl_mines_start`, `rl_arcade_state`:
  the commit-hash computation now calls `pg_catalog.sha256` (the built-in
  sha256 lives in pg_catalog on this Postgres version, while gen_random_bytes
  stays in the extensions schema).

2. Notes
- Behavior unchanged; fixes function lookup inside the pinned search_path.
*/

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
    'commit_hash', encode(pg_catalog.sha256(('seed:' || v_seed)::bytea), 'hex'),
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
    'commit_hash', encode(pg_catalog.sha256(('seed:' || v_seed)::bytea), 'hex'),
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
    'commit_hash', encode(pg_catalog.sha256(('mines:' || v_session.session_id::text)::bytea), 'hex'),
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
             encode(pg_catalog.sha256(('seed:' || v_seed)::bytea), 'hex')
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
