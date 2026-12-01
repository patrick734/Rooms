-- Elysium: room coins trade in Uniswap v4 pools against a quote asset (a tokenized stock or HYPE), so swaps are
-- recorded in the quote asset with a USD value, and verified PnL is in USD.

-- Every v4 pool the PoolManager has initialized (read by the indexer from its Initialize events).
create table pools (
  id           text primary key,
  currency0    text not null,
  currency1    text not null,
  fee          int not null,
  tick_spacing int not null,
  hooks        text not null,
  block        bigint not null
);
create index pools_currency0 on pools (currency0);
create index pools_currency1 on pools (currency1);

-- Swaps keep the chain they happened on; rows from before the move stay but no longer count.
alter table swaps add column chain_id int not null default 8453;
alter table swaps alter column chain_id drop default;
alter table swaps rename column eth_wei to quote_amount;
alter table swaps rename column fee_wei to fee_amount;
alter table swaps add column quote text;
alter table swaps add column usd numeric;
alter table swaps add column log_index int;

-- PnL is rebuilt in USD from this chain's swaps.
delete from pnl_stats;
alter table pnl_stats rename column pnl_wei to pnl_usd;
alter table pnl_stats alter column pnl_usd type numeric;

-- Price snapshots for room coins (sparklines and 24h change), taken by the indexer.
create table coin_prices (
  coin      text not null,
  at        timestamptz not null,
  price_usd numeric not null,
  primary key (coin, at)
);
