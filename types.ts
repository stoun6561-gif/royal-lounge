export type View =
  | 'lobby'
  | 'fruit'
  | 'veggie'
  | 'slots'
  | 'roulette'
  | 'mines'
  | 'bonus'
  | 'store'
  | 'ranks'

export type HeatStage = 'calm' | 'heating' | 'critical'
export type VipTier = 'gold' | 'platinum' | 'royal'
export type ArcadeId = 'fruit' | 'veggie'

export type Profile = {
  id: string
  display_name: string
  coin_balance: number
  lifetime_wagered: number
  vip_tier: VipTier
  last_bonus_on: string | null
}

export type JackpotFeed = {
  current_jackpot: number
  heat_stage: HeatStage
  explosion_count: number
}

export type FeedItem = {
  id: number
  created_at: string
  event_type: string
  game_type: string | null
  display_name: string | null
  message: string
  amount: number | null
  explosion_id: number | null
}

export type LeaderRow = {
  display_name: string
  won: number
}

export type ArcadeRound = {
  round_id: string
  round_number: number
  status: 'betting' | 'settled'
  closes_at: string
  ms_remaining: number
  commit_hash: string
  winning_symbol: string | null
  base_multiplier: number | null
  applied_multiplier: number | null
  bonus_reels: number[] | null
  bonus_double: boolean | null
  server_seed: string | null
  my_bets: Record<string, number>
  my_stake: number
  my_payout: number
}

export type ArcadeEnvelope = {
  game_type: ArcadeId
  server_now: string
  recent_symbols: string[]
  balance: number
  today_win: number
  vip_tier: VipTier
  current_jackpot: number
  heat_stage: HeatStage
  current: ArcadeRound | null
  settled: ArcadeRound | null
  explosion: ExplosionPayload | null
}

export type ExplosionPayload = {
  explosion_id: number
  pool: number
  personal_payout: number
  winner_name: string
  role: 'trigger' | 'rain'
}

export type ChipPlacement = {
  symbol: string
  amount: number
  idempotency_key?: string
}

export type SlotsResult = {
  reels: string[]
  multiplier: number
  payout: number
  server_seed: string
  commit_hash: string
  balance: number
  today_win: number
  vip_tier: VipTier
}

export type RouletteBet = {
  kind: 'straight' | 'color' | 'parity' | 'half' | 'dozen' | 'column'
  number?: number
  value?: string | number
  amount: number
}

export type RouletteResult = {
  number: number
  payout: number
  stake: number
  server_seed: string
  commit_hash: string
  balance: number
  today_win: number
  vip_tier: VipTier
}

export type MinesState = {
  session_id: string
  status: 'active' | 'bust' | 'cashed'
  bet: number
  mine_count: number
  revealed: number[]
  mines: number[] | null
  fair_multiplier: number
  payout: number
  commit_hash: string
  server_seed: string | null
  balance: number
  today_win: number
  vip_tier: VipTier
  resumed?: boolean
}

export type Snapshot = {
  profile: Profile
  today_win: number
  bonus_available: boolean
  jackpot: JackpotFeed
  leaderboard: LeaderRow[]
  feed: FeedItem[]
  reconciliation: { balanced: boolean; balance: number; ledger: number }
}
