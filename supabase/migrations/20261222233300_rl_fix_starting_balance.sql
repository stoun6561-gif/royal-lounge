/*
# Royal Lounge — fix starting balance default

1. Modified Tables
- `players`: the coin_balance column default changes from 1000 to 0. New players
  receive their 1,000 coin welcome grant through the ledger (rl_adjust), so the
  default must be zero or the balance would double-count and the ledger would
  not reconcile. No existing rows are touched.
*/

ALTER TABLE players ALTER COLUMN coin_balance SET DEFAULT 0;
