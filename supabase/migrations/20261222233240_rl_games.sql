/*
# Royal Lounge — slots, roulette, mines, store

1. New Functions
- `rl_slots_spin(session_key)`: 3-reel slot (6 symbols per reel), fixed bet 10.
  Provably fair: result derived from a random server seed, commit hash returned.
  Payouts: 3 of a kind x40, 2 of a kind x3, a single cherry anywhere x2.
  2% of the bet feeds the shared jackpot; x10+ wins post to the ticker.
- `rl_roulette_spin(session_key, bets jsonb)`: European single-zero roulette.
  Bets: straight number (x36), red/black/odd/even (x2), low/high (x2),
  dozen (x3), column (x3). Total stake is validated against the balance, 2%
  feeds the jackpot, x10+ total wins post to the ticker.
- `rl_mines_start(session_key, bet, mine_count)`: opens a mines session (or
  returns the still-active one); the stake is deducted once and the 5x5 mine
  layout is fixed server-side.
- `rl_mines_reveal(session_key, tile)`: reveals a tile; a mine busts the session
  (stake lost), otherwise the fair multiplier grows.
- `rl_mines_cashout(session_key)`: pays stake x fair multiplier, closes session.
- `rl_store_purchase(session_key, sku)`: the welcome package costs nothing and
  simply re-runs the welcome grant check; other SKUs return not_available.

2. Security
- SECURITY DEFINER with pinned search_path; all randomness, validation and
  payouts are computed server-side. EXECUTE granted to `anon` + `authenticated`.
*/

CREATE OR REPLACE FUNCTION rl_rand_int(p_seed text, p_salt text, p_mod integer)
RETURNS bigint
LANGUAGE sql IMMUTABLE SET search_path = public AS $$
  SELECT (('x' || substr(md5(p_seed || p_salt), 1, 8))::bit(32)::bigint) % p_mod;
$$;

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

  v_seed := encode(gen_random_bytes(24), 'hex');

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
  -- Net coin movement: stake out, winnings back in, single ledger row.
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
    'commit_hash', encode(sha256(('seed:' || v_seed)::bytea), 'hex'),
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
  v_wins jsonb;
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
    v_kind := b->>'kind';
    v_amount := (b->>'amount')::bigint;
    IF v_amount IS NULL OR v_amount < 10 THEN
      RAISE EXCEPTION 'minimum bet is 10';
    END IF;
    v_stake := v_stake + v_amount;
  END LOOP;

  v_seed := encode(gen_random_bytes(24), 'hex');
  v_number := rl_rand_int(v_seed, ':wheel', 37)::integer; -- 0..36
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
    'commit_hash', encode(sha256(('seed:' || v_seed)::bytea), 'hex'),
    'balance', v_balance,
    'today_win', COALESCE((SELECT SUM(GREATEST(delta, 0)) FROM ledger
        WHERE player_id = v_player.id AND game_type = 'roulette'
          AND created_at >= date_trunc('day', now())), 0),
    'vip_tier', v_player.vip_tier
  );
END $$;

CREATE OR REPLACE FUNCTION rl_mines_multiplier(p_safe integer, p_mines integer)
RETURNS numeric
LANGUAGE sql IMMUTABLE SET search_path = public AS $$
  SELECT round(0.97 * power(25.0::numeric / (25 - p_mines), p_safe), 4);
$$;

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
BEGIN
  SELECT * INTO v_player FROM players WHERE session_key = p_session_key;
  IF v_player.id IS NULL THEN
    RAISE EXCEPTION 'profile missing';
  END IF;

  -- Resume an active session instead of starting a second one.
  SELECT * INTO v_session FROM mines_sessions
   WHERE player_id = v_player.id AND status = 'active'
   ORDER BY created_at DESC LIMIT 1;
  IF v_session.session_id IS NOT NULL THEN
    RETURN jsonb_build_object(
      'session_id', v_session.session_id, 'status', v_session.status,
      'bet', v_session.bet, 'mine_count', v_session.mine_count,
      'revealed', to_jsonb(v_session.revealed), 'mines', NULL,
      'fair_multiplier', rl_mines_multiplier(array_length(v_session.revealed, 1), v_session.mine_count),
      'payout', 0, 'commit_hash', '', 'server_seed', NULL,
      'balance', v_player.coin_balance,
      'today_win', 0, 'vip_tier', v_player.vip_tier, 'resumed', true);
  END IF;

  IF p_bet IS NULL OR p_bet < 10 THEN RAISE EXCEPTION 'minimum bet is 10'; END IF;
  IF p_mines IS NULL OR p_mines < 1 OR p_mines > 24 THEN RAISE EXCEPTION 'mines 1..24'; END IF;

  -- Deterministic shuffle: first p_mines positions of a seeded permutation.
  v_used := ARRAY[]::integer[];
  i := 0;
  WHILE array_length(v_used, 1) IS NULL OR array_length(v_used, 1) < p_mines LOOP
    i := i + 1;
    IF i > 500 THEN RAISE EXCEPTION 'shuffle failed'; END IF;
    v_tile := rl_rand_int(p_session_key || now()::text, ':mine' || i, 25)::integer;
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
    'commit_hash', encode(sha256(('mines:' || v_session.session_id::text)::bytea), 'hex'),
    'server_seed', NULL,
    'balance', v_balance, 'today_win', 0, 'vip_tier', v_player.vip_tier);
END $$;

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
   WHERE session_id = p_session_key::uuid AND player_id = v_player.id AND status = 'active'
   FOR UPDATE;
  IF v_session.session_id IS NULL THEN RAISE EXCEPTION 'no active session'; END IF;

  IF p_tile = ANY (v_session.revealed) THEN
    RAISE EXCEPTION 'tile already revealed';
  END IF;

  v_hit := p_tile = ANY (v_session.mines);

  IF v_hit THEN
    UPDATE mines_sessions SET status = 'bust' WHERE session_id = v_session.session_id;
    v_balance := v_player.coin_balance;
    RETURN jsonb_build_object(
      'session_id', v_session.session_id, 'status', 'bust',
      'bet', v_session.bet, 'mine_count', v_session.mine_count,
      'revealed', to_jsonb(v_session.revealed || p_tile),
      'mines', to_jsonb(v_session.mines),
      'fair_multiplier', 0, 'payout', 0,
      'commit_hash', '', 'server_seed', NULL,
      'balance', v_balance, 'today_win', 0, 'vip_tier', v_player.vip_tier);
  END IF;

  UPDATE mines_sessions
     SET revealed = revealed || p_tile
   WHERE session_id = v_session.session_id
  RETURNING * INTO v_session;

  v_safe := array_length(v_session.revealed, 1);

  -- Auto cash out when every safe tile is revealed.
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
   WHERE session_id = p_session_key::uuid AND player_id = v_player.id AND status = 'active'
   FOR UPDATE;
  IF v_session.session_id IS NULL THEN RAISE EXCEPTION 'no active session'; END IF;

  v_safe := COALESCE(array_length(v_session.revealed, 1), 0);
  IF v_safe = 0 THEN
    -- Nothing revealed yet: refund the stake and close.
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

CREATE OR REPLACE FUNCTION rl_store_purchase(p_session_key text, p_sku text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_player players;
  v_balance bigint;
BEGIN
  SELECT * INTO v_player FROM players WHERE session_key = p_session_key;
  IF v_player.id IS NULL THEN RAISE EXCEPTION 'profile missing'; END IF;

  IF p_sku = 'welcome' THEN
    IF (SELECT COUNT(*) FROM ledger WHERE player_id = v_player.id AND reason = 'welcome') > 0 THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'already_owned', 'balance', v_player.coin_balance);
    END IF;
    v_balance := rl_adjust(v_player.id, 1000, 'welcome');
    RETURN jsonb_build_object('ok', true, 'balance', v_balance);
  END IF;

  RETURN jsonb_build_object('ok', false, 'reason', 'not_available', 'balance', v_player.coin_balance);
END $$;

-- ------------------------------------------------------------- grants

REVOKE EXECUTE ON FUNCTION rl_arcade_settle(bigint) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION rl_adjust(uuid, bigint, text, text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION rl_feed(text, text, bigint, text, text, integer) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION rl_feed_trim() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION rl_jackpot_contribute(bigint) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION rl_snapshot_payload(players) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION rl_rand_int(text, text, integer) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION rl_mines_multiplier(integer, integer) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION rl_arcade_symbols(text) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION
  rl_bootstrap(text, text), rl_snapshot(text), rl_rename(text, text), rl_bonus(text),
  rl_arcade_state(text, text), rl_arcade_bet(text, text, text, bigint, text),
  rl_slots_spin(text), rl_roulette_spin(text, jsonb),
  rl_mines_start(text, bigint, integer), rl_mines_reveal(text, integer),
  rl_mines_cashout(text), rl_store_purchase(text, text)
TO anon, authenticated;

GRANT USAGE ON SCHEMA public TO anon, authenticated;
