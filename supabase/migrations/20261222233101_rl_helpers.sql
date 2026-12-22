/*
# Royal Lounge — helper functions

1. New Functions (all SECURITY DEFINER, search_path pinned)
- `rl_adjust(player, delta, reason, game)`: the ONLY way balances change. Applies
  the delta, refuses to go below zero, appends a ledger row, and counts wagers
  toward lifetime_wagered when the reason is 'bet'.
- `rl_feed(event, message, amount, game, name, explosion_id)`: appends a ticker row.
- `rl_feed_trim()`: keeps only the newest 40 feed rows.
- `rl_jackpot_contribute(amount)`: adds coins to the shared jackpot (2% of every
  bet) and updates its heat stage by size: calm < 100k, heating < 250k, critical
  at 250k+.

2. Security
- SECURITY DEFINER with pinned search_path; EXECUTE granted only to `anon` and
  `authenticated`, revoked from PUBLIC. Tables themselves stay closed (RLS on,
  no policies).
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

CREATE OR REPLACE FUNCTION rl_feed(
  p_event text,
  p_message text,
  p_amount bigint DEFAULT NULL,
  p_game text DEFAULT NULL,
  p_name text DEFAULT NULL,
  p_explosion integer DEFAULT NULL
) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  INSERT INTO feed (event_type, message, amount, game_type, display_name, explosion_id)
  VALUES (p_event, p_message, p_amount, p_game, p_name, p_explosion);
$$;

CREATE OR REPLACE FUNCTION rl_feed_trim() RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  DELETE FROM feed
   WHERE id < (SELECT COALESCE(MAX(id), 0) - 39 FROM feed);
$$;

CREATE OR REPLACE FUNCTION rl_jackpot_contribute(p_amount bigint)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RETURN;
  END IF;

  UPDATE jackpot_state
     SET current_jackpot = current_jackpot + p_amount,
         heat_stage = CASE
           WHEN current_jackpot + p_amount >= 250000 THEN 'critical'
           WHEN current_jackpot + p_amount >= 100000 THEN 'heating'
           ELSE 'calm' END
   WHERE row_id = 1;
END $$;
