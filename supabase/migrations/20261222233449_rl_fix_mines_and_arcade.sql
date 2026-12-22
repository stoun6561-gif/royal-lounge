/*
# Royal Lounge — fix mines session lookup and arcade recent-symbols query

1. Modified Functions
- `rl_mines_reveal` / `rl_mines_cashout`: the first argument is the PLAYER's
  session key (text), not the mines session id. The functions now look up the
  player's ACTIVE mines session instead of casting the argument to uuid.
- `rl_arcade_state`: the recent-symbols subquery now exposes `id` so the outer
  aggregate can order by it ("column id does not exist" fix).

2. Notes
- Behavior otherwise unchanged.
*/

CREATE OR REPLACE FUNCTION rl_mines_reveal(p_session_key text, p_tile integer)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_player players;
  v_session mines_sessions;
  v_hit boolean;
  v_safe integer;
  v_balance bigint;
BEGIN
  IF p_tile IS NULL OR p_tile < 0 OR p_tile > 24 THEN
    RAISE EXCEPTION 'invalid tile';
  END IF;
  SELECT * INTO v_player FROM players WHERE session_key = p_session_key;
  IF v_player.id IS NULL THEN RAISE EXCEPTION 'profile missing'; END IF;

  SELECT * INTO v_session FROM mines_sessions
   WHERE player_id = v_player.id AND status = 'active'
   ORDER BY created_at DESC LIMIT 1 FOR UPDATE;
  IF v_session.session_id IS NULL THEN RAISE EXCEPTION 'no active session'; END IF;

  IF p_tile = ANY (v_session.revealed) THEN
    RAISE EXCEPTION 'tile already revealed';
  END IF;

  v_hit := p_tile = ANY (v_session.mines);

  IF v_hit THEN
    UPDATE mines_sessions SET status = 'bust' WHERE session_id = v_session.session_id;
    RETURN jsonb_build_object(
      'session_id', v_session.session_id, 'status', 'bust',
      'bet', v_session.bet, 'mine_count', v_session.mine_count,
      'revealed', to_jsonb(v_session.revealed || p_tile),
      'mines', to_jsonb(v_session.mines),
      'fair_multiplier', 0, 'payout', 0,
      'commit_hash', '', 'server_seed', NULL,
      'balance', v_player.coin_balance, 'today_win', 0, 'vip_tier', v_player.vip_tier);
  END IF;

  UPDATE mines_sessions
     SET revealed = revealed || p_tile
   WHERE session_id = v_session.session_id
  RETURNING * INTO v_session;

  v_safe := array_length(v_session.revealed, 1);

  IF v_safe = 25 - v_session.mine_count THEN
    DECLARE
      v_payout bigint := floor(v_session.bet * rl_mines_multiplier(v_safe, v_session.mine_count));
    BEGIN
      UPDATE mines_sessions SET status = 'cashed' WHERE session_id = v_session.session_id;
      v_balance := rl_adjust(v_player.id, v_payout, 'mines win', 'mines');
      RETURN jsonb_build_object(
        'session_id', v_session.session_id, 'status', 'cashed',
        'bet', v_session.bet, 'mine_count', v_session.mine_count,
        'revealed', to_jsonb(v_session.revealed), 'mines', to_jsonb(v_session.mines),
        'fair_multiplier', rl_mines_multiplier(v_safe, v_session.mine_count),
        'payout', v_payout, 'commit_hash', '', 'server_seed', NULL,
        'balance', v_balance, 'today_win', 0, 'vip_tier', v_player.vip_tier);
    END;
  END IF;

  RETURN jsonb_build_object(
    'session_id', v_session.session_id, 'status', 'active',
    'bet', v_session.bet, 'mine_count', v_session.mine_count,
    'revealed', to_jsonb(v_session.revealed), 'mines', NULL,
    'fair_multiplier', rl_mines_multiplier(v_safe, v_session.mine_count),
    'payout', floor(v_session.bet * rl_mines_multiplier(v_safe, v_session.mine_count)),
    'commit_hash', '', 'server_seed', NULL,
    'balance', v_player.coin_balance, 'today_win', 0, 'vip_tier', v_player.vip_tier);
END $$;

CREATE OR REPLACE FUNCTION rl_mines_cashout(p_session_key text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_player players;
  v_session mines_sessions;
  v_safe integer;
  v_payout bigint;
  v_balance bigint;
BEGIN
  SELECT * INTO v_player FROM players WHERE session_key = p_session_key;
  IF v_player.id IS NULL THEN RAISE EXCEPTION 'profile missing'; END IF;

  SELECT * INTO v_session FROM mines_sessions
   WHERE player_id = v_player.id AND status = 'active'
   ORDER BY created_at DESC LIMIT 1 FOR UPDATE;
  IF v_session.session_id IS NULL THEN RAISE EXCEPTION 'no active session'; END IF;

  v_safe := COALESCE(array_length(v_session.revealed, 1), 0);
  IF v_safe = 0 THEN
    UPDATE mines_sessions SET status = 'cashed' WHERE session_id = v_session.session_id;
    v_balance := rl_adjust(v_player.id, v_session.bet, 'mines refund', 'mines');
    RETURN jsonb_build_object(
      'session_id', v_session.session_id, 'status', 'cashed',
      'bet', v_session.bet, 'mine_count', v_session.mine_count,
      'revealed', to_jsonb(v_session.revealed), 'mines', to_jsonb(v_session.mines),
      'fair_multiplier', 1, 'payout', v_session.bet, 'commit_hash', '', 'server_seed', NULL,
      'balance', v_balance, 'today_win', 0, 'vip_tier', v_player.vip_tier);
  END IF;

  v_payout := floor(v_session.bet * rl_mines_multiplier(v_safe, v_session.mine_count));
  UPDATE mines_sessions SET status = 'cashed' WHERE session_id = v_session.session_id;
  v_balance := rl_adjust(v_player.id, v_payout, 'mines win', 'mines');

  RETURN jsonb_build_object(
    'session_id', v_session.session_id, 'status', 'cashed',
    'bet', v_session.bet, 'mine_count', v_session.mine_count,
    'revealed', to_jsonb(v_session.revealed), 'mines', to_jsonb(v_session.mines),
    'fair_multiplier', rl_mines_multiplier(v_safe, v_session.mine_count),
    'payout', v_payout, 'commit_hash', '', 'server_seed', NULL,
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
      SELECT jsonb_agg(s.winning_symbol ORDER BY s.id DESC)
        FROM (SELECT id, winning_symbol FROM arcade_rounds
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
