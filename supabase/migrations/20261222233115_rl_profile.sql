/*
# Royal Lounge — profile, snapshot, daily bonus

1. New Functions
- `rl_bootstrap(session_key, name)`: returns or creates the player by private
  device key. First-time players get a 1,000 coin welcome grant (ledger-recorded).
  Returns the full lobby snapshot: profile, today's win total, bonus availability,
  jackpot, top-10 leaderboard (by lifetime wagered), newest 40 feed rows, and a
  balance-vs-ledger reconciliation.
- `rl_rename(session_key, name)`: change display name (trimmed, max 24 chars).
- `rl_bonus(session_key)`: claim 100 coins once per calendar day; feeds the ticker.
- `rl_snapshot(session_key)`: same snapshot payload as bootstrap, without touching
  the profile — used for periodic refresh.

2. Security
- SECURITY DEFINER, pinned search_path, EXECUTE granted to `anon` + `authenticated`
  (the app has no sign-in; players are anonymous device profiles).
*/

CREATE OR REPLACE FUNCTION rl_snapshot_payload(p_player players)
RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object(
    'profile', to_jsonb(p_player),
    'today_win', COALESCE((SELECT SUM(GREATEST(delta, 0)) FROM ledger
       WHERE player_id = p_player.id AND game_type IS NOT NULL
         AND created_at >= date_trunc('day', now())), 0),
    'bonus_available', (p_player.last_bonus_on IS NULL OR p_player.last_bonus_on < CURRENT_DATE),
    'jackpot', (SELECT jsonb_build_object(
        'current_jackpot', current_jackpot,
        'heat_stage', heat_stage,
        'explosion_count', explosion_count)
     FROM jackpot_state WHERE row_id = 1),
    'leaderboard', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('display_name', display_name, 'won', lifetime_wagered)
                       ORDER BY lifetime_wagered DESC)
      FROM (SELECT display_name, lifetime_wagered
            FROM players ORDER BY lifetime_wagered DESC LIMIT 10) t
    ), '[]'::jsonb),
    'feed', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                 'id', id, 'created_at', created_at, 'event_type', event_type,
                 'game_type', game_type, 'display_name', display_name,
                 'message', message, 'amount', amount, 'explosion_id', explosion_id)
                 ORDER BY id DESC)
      FROM (SELECT * FROM feed ORDER BY id DESC LIMIT 40) f
    ), '[]'::jsonb),
    'reconciliation', jsonb_build_object(
      'balanced', (SELECT COALESCE(SUM(delta), 0) FROM ledger WHERE player_id = p_player.id) = p_player.coin_balance,
      'balance', p_player.coin_balance,
      'ledger', (SELECT COALESCE(SUM(delta), 0) FROM ledger WHERE player_id = p_player.id)
    )
  );
$$;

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

  -- First-ever visit: welcome grant (also recorded in the ledger).
  IF (SELECT COUNT(*) FROM ledger WHERE player_id = v_player.id) = 0 THEN
    v_new_balance := rl_adjust(v_player.id, 1000, 'welcome');
    SELECT * INTO v_player FROM players WHERE id = v_player.id;
    PERFORM rl_feed('welcome', v_player.display_name || ' انضم إلى الصالة الملكية', 1000, NULL, v_player.display_name);
    PERFORM rl_feed_trim();
  END IF;

  RETURN rl_snapshot_payload(v_player);
END $$;

CREATE OR REPLACE FUNCTION rl_snapshot(p_session_key text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_player players;
BEGIN
  SELECT * INTO v_player FROM players WHERE session_key = p_session_key;
  IF v_player.id IS NULL THEN
    RAISE EXCEPTION 'profile missing';
  END IF;
  RETURN rl_snapshot_payload(v_player);
END $$;

CREATE OR REPLACE FUNCTION rl_rename(p_session_key text, p_name text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_player players;
BEGIN
  UPDATE players SET display_name = left(trim(p_name), 24)
   WHERE session_key = p_session_key AND length(trim(p_name)) >= 2
  RETURNING * INTO v_player;
  IF v_player.id IS NULL THEN
    RAISE EXCEPTION 'invalid name or profile missing';
  END IF;
  RETURN to_jsonb(v_player);
END $$;

CREATE OR REPLACE FUNCTION rl_bonus(p_session_key text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_player players;
  v_new_balance bigint;
BEGIN
  SELECT * INTO v_player FROM players WHERE session_key = p_session_key;
  IF v_player.id IS NULL THEN
    RAISE EXCEPTION 'profile missing';
  END IF;

  IF v_player.last_bonus_on IS NOT NULL AND v_player.last_bonus_on >= CURRENT_DATE THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'already_claimed', 'balance', v_player.coin_balance);
  END IF;

  v_new_balance := rl_adjust(v_player.id, 100, 'daily bonus');
  UPDATE players SET last_bonus_on = CURRENT_DATE WHERE id = v_player.id;

  PERFORM rl_feed('bonus', v_player.display_name || ' حصل على مكافأة اليوم', 100, NULL, v_player.display_name);
  PERFORM rl_feed_trim();

  RETURN jsonb_build_object('ok', true, 'amount', 100, 'balance', v_new_balance);
END $$;
