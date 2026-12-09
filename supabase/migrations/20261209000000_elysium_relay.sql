-- Elysium xStocks: the relay worker sends HyperCore prices and xStock multiplier schedules
-- from HyperEVM to Elysium every 10 minutes (PriceOracle heartbeat for these feeds: 1 hour).
-- It does nothing until ELYSIUM_RELAYS is set, so this is safe on any deployment.
select cron.schedule('cordon-elysium-relay', '*/10 * * * *', $$select public.invoke_worker('elysium-relay')$$);
