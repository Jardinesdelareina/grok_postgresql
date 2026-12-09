create table if not exists observability.access_log
(
    ts          DateTime,
    host        LowCardinality(String),
    method      LowCardinality(String),
    path        String,
    status      UInt16,
    bytes       UInt32,
    latency_ms  UInt32,
    country     LowCardinality(String),
    user_agent  String
)
engine = MergeTree
partition by toYYYYMM(ts)
order by (host, ts);