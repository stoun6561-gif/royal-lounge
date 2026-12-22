/*
# Royal Lounge — schema and game logic

1. New Tables
- `players`: one row per visitor (identified by a private device key, no sign-in).
  Holds display name, coin balance, lifetime wagered, VIP tier, last daily-bonus date.
- `jackpot_state`: single row (row_id = 1) holding the shared progressive jackpot,
  its heat stage (calm / heating / critical) and an explosion counter.
- `ledger`: append-only money trail. Every coin movement (signup grant, bets, wins,
  bonuses, store purchases) is recorded so the balance can be reconciled.
- `feed`: public ticker events (big wins, jackpot explosions).
- `arcade_rounds`: 30-second betting rounds for the fruit/veggie machines, with a
  server seed + commit hash for verifiable results.
- `arcade_bets`: chips placed per round/symbol, with idempotency key and payout.
- `mines_sessions`: mines game sessions (bet, mine layout, revealed tiles, status).

2. Security
- RLS is ENABLED on every table with NO direct policies: the browser cannot read or
  write any table directly. All access happens through SECURITY DEFINER functions
  (pinned search_path) granted only to `anon` and `authenticated`.
- Every balance change goes through the `rl_adjust` helper which also appends to the
  ledger, so balances and ledger always reconcile.
*/

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE IF NOT EXISTS players (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_key text NOT NULL UNIQUE,
  display_name text NOT NULL,
  coin_balance bigint NOT NULL DEFAULT 1000 CHECK (coin_balance >= 0),
  lifetime_wagered bigint NOT NULL DEFAULT 0,
  vip_tier text NOT NULL DEFAULT 'gold' CHECK (vip_tier IN ('gold', 'platinum', 'royal')),
  last_bonus_on date,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS jackpot_state (
  row_id integer PRIMARY KEY DEFAULT 1 CHECK (row_id = 1),
  current_jackpot bigint NOT NULL DEFAULT 1000,
  heat_stage text NOT NULL DEFAULT 'calm' CHECK (heat_stage IN ('calm', 'heating', 'critical')),
  explosion_count integer NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS ledger (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  player_id uuid NOT NULL REFERENCES players(id) ON DELETE CASCADE,
  delta bigint NOT NULL,
  reason text NOT NULL,
  game_type text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS feed (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  created_at timestamptz NOT NULL DEFAULT now(),
  event_type text NOT NULL,
  game_type text,
  display_name text,
  message text NOT NULL,
  amount bigint,
  explosion_id integer
);

CREATE TABLE IF NOT EXISTS arcade_rounds (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  game_type text NOT NULL CHECK (game_type IN ('fruit', 'veggie')),
  round_number bigint NOT NULL,
  status text NOT NULL DEFAULT 'betting' CHECK (status IN ('betting', 'settled')),
  closes_at timestamptz NOT NULL,
  server_seed text,
  commit_hash text NOT NULL,
  winning_symbol text,
  base_multiplier integer,
  bonus_double boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (game_type, round_number)
);

CREATE TABLE IF NOT EXISTS arcade_bets (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  round_id bigint NOT NULL REFERENCES arcade_rounds(id) ON DELETE CASCADE,
  player_id uuid NOT NULL REFERENCES players(id) ON DELETE CASCADE,
  symbol text NOT NULL,
  amount bigint NOT NULL CHECK (amount > 0),
  idempotency_key text,
  paid_out bigint,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (idempotency_key)
);

CREATE TABLE IF NOT EXISTS mines_sessions (
  session_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  player_id uuid NOT NULL REFERENCES players(id) ON DELETE CASCADE,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'bust', 'cashed')),
  bet bigint NOT NULL CHECK (bet > 0),
  mine_count integer NOT NULL CHECK (mine_count BETWEEN 1 AND 24),
  mines integer[] NOT NULL,
  revealed integer[] NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE players ENABLE ROW LEVEL SECURITY;
ALTER TABLE jackpot_state ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger ENABLE ROW LEVEL SECURITY;
ALTER TABLE feed ENABLE ROW LEVEL SECURITY;
ALTER TABLE arcade_rounds ENABLE ROW LEVEL SECURITY;
ALTER TABLE arcade_bets ENABLE ROW LEVEL SECURITY;
ALTER TABLE mines_sessions ENABLE ROW LEVEL SECURITY;

-- Ensure the single jackpot row exists.
INSERT INTO jackpot_state (row_id) VALUES (1) ON CONFLICT (row_id) DO NOTHING;
