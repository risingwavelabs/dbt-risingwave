# Configuration

This page documents the adapter-specific settings supported by `dbt-risingwave`.

## Profile Configuration

The basic dbt profile looks like this:

```yaml
default:
  outputs:
    dev:
      type: risingwave
      host: 127.0.0.1
      user: root
      pass: ""
      dbname: dev
      port: 4566
      schema: public
  target: dev
```

The adapter also supports several RisingWave session settings directly in the profile. When these are present, `dbt-risingwave` issues the corresponding `SET` statements as soon as the connection opens.

```yaml
default:
  outputs:
    dev:
      type: risingwave
      host: 127.0.0.1
      user: root
      pass: ""
      dbname: dev
      port: 4566
      schema: public
      streaming_parallelism: 2
      streaming_parallelism_for_backfill: 2
      streaming_max_parallelism: 8
      streaming_cache_refill_policy: both
      enable_serverless_backfill: true
      backfill_rate_limit: 1000
      streaming_parallelism_for_materialized_view: 4
      enable_index_selection: true
  target: dev
```

Supported adapter-specific profile keys:

| Key | Description |
| --- | --- |
| `streaming_parallelism` | Sets `SET streaming_parallelism = ...` for the session. |
| `streaming_parallelism_for_backfill` | Sets `SET streaming_parallelism_for_backfill = ...` for the session. |
| `streaming_max_parallelism` | Sets `SET streaming_max_parallelism = ...` for the session. |
| `streaming_cache_refill_policy` | Sets the initial cache refill policy for streaming jobs created in the session. |
| `enable_serverless_backfill` | Sets `SET enable_serverless_backfill = true/false` for the session. |
| `backfill_rate_limit` | Sets `SET backfill_rate_limit = ...` for the session. |
| `source_rate_limit` | Sets `SET source_rate_limit = ...` for the session. |
| `sink_rate_limit` | Sets `SET sink_rate_limit = ...` for the session. |
| `streaming_parallelism_for_materialized_view` | Sets `SET streaming_parallelism_for_materialized_view = ...` for the session. |
| `streaming_parallelism_for_source` | Sets `SET streaming_parallelism_for_source = ...` for the session. |
| `streaming_parallelism_for_table` | Sets `SET streaming_parallelism_for_table = ...` for the session. |
| `streaming_parallelism_for_sink` | Sets `SET streaming_parallelism_for_sink = ...` for the session. |
| `streaming_parallelism_for_index` | Sets `SET streaming_parallelism_for_index = ...` for the session. |
| `enable_index_selection` | Sets `SET enable_index_selection = true/false` for the session. |
| `statement_retries` | Maximum number of retries after a transient error. Defaults to `0` (disabled). |

Set `statement_retries` to a positive integer only if your SQL is safe to repeat. A retry reruns the model's entire SQL, including any `sql_header`. RisingWave runs statements one at a time without a transaction, so statements that already succeeded run again.

`background_ddl` is supported as a model config rather than a profile key because the adapter must issue an object-specific `WAIT` after background DDL submissions to preserve dbt's dependency semantics.

## Model Configuration

The adapter also supports RisingWave-specific model configs. These can be set in `config(...)` blocks or in `dbt_project.yml`.

### Schema Authorization

Use `schema_authorization` to set the owner of schemas created by dbt:

```sql
{{ config(materialized='table', schema_authorization='my_role') }}

select *
from ...
```

Or globally:

```yaml
models:
  my_project:
    +schema_authorization: my_role
```

Generated SQL:

```sql
create schema if not exists <schema_name> authorization "my_role"
```

### SQL Header

Use `sql_header` to prepend custom SQL before the main statement:

```sql
{{ config(
    materialized='table',
    sql_header='set query_mode = local;'
) }}

select *
from ...
```

The adapter appends its own RisingWave session settings after the custom header when those configs are present.

### Native Session Model Configs

You can override supported RisingWave session settings for an individual model. These configs are emitted in the SQL header before the model DDL runs:

```sql
{{ config(
    materialized='materialized_view',
    streaming_parallelism=2,
    streaming_parallelism_for_backfill=2,
    streaming_max_parallelism=8,
    streaming_cache_refill_policy='both',
    streaming_parallelism_for_materialized_view=4,
    backfill_rate_limit=1000,
    enable_index_selection=true
) }}

select *
from {{ ref('events') }}
```

Supported model configs:

| Key | Description |
| --- | --- |
| `streaming_parallelism` | Sets the initial streaming parallelism for streaming jobs. |
| `streaming_parallelism_for_backfill` | Sets streaming parallelism for backfill. |
| `streaming_max_parallelism` | Sets the maximum future streaming parallelism. |
| `streaming_cache_refill_policy` | Sets the initial cache refill policy for streaming jobs created by the model. |
| `streaming_parallelism_for_materialized_view` | Sets materialized-view-specific streaming parallelism. |
| `streaming_parallelism_for_source` | Sets source-specific streaming parallelism. |
| `streaming_parallelism_for_table` | Sets table-specific streaming parallelism. |
| `streaming_parallelism_for_sink` | Sets sink-specific streaming parallelism. |
| `streaming_parallelism_for_index` | Sets index-specific streaming parallelism. |
| `backfill_rate_limit` | Sets the backfill rate limit for MV/source/sink backfilling. Also applies to the backfills of the indexes the model creates; to limit only the materialized view, see [Materialized View Options](#materialized-view-options). |
| `source_rate_limit` | Sets the source rate limit. |
| `sink_rate_limit` | Sets the sink rate limit. |
| `enable_serverless_backfill` | Enables or disables serverless backfill for streaming queries. |
| `background_ddl` | Runs supported DDL in the background and waits before dbt continues. |
| `enable_index_selection` | Enables or disables index selection while planning the model SQL. |

`streaming_cache_refill_policy` accepts `enabled`, `disabled`, `streaming`,
`serving`, or `both`. It is persisted when RisingWave creates a streaming job;
changing the dbt config alone does not update an existing job. Rebuild the model,
for example with `--full-refresh`, when changing the policy for an existing model.

These configs can also be set globally in `dbt_project.yml`:

```yaml
models:
  my_project:
    +streaming_parallelism_for_backfill: 2
    +streaming_cache_refill_policy: both
    +backfill_rate_limit: 1000
    +enable_index_selection: true
```

### Serverless Backfill

Use `enable_serverless_backfill` to enable serverless backfills for streaming queries on a per-model basis:

```sql
{{ config(
    materialized='materialized_view',
    enable_serverless_backfill=true
) }}

select *
from {{ ref('events') }}
```

Or set it globally in `dbt_project.yml`:

```yaml
models:
  my_project:
    +enable_serverless_backfill: true
```

This emits `set enable_serverless_backfill = true;` before the model DDL runs.

### Backfill Order

RisingWave 2.5 and later can control the initial backfill sequence of upstream
relations for a materialized view. Configure `backfill_order` as a non-empty
list of fixed dependency edges:

```sql
{{ config(
    materialized='materialized_view',
    backfill_order=[
        "{{ ref('user_history') }} -> {{ ref('user_events') }}",
        "{{ ref('account_history') }} -> {{ ref('user_events') }}"
    ]
) }}

select ...
from {{ ref('user_events') }}
join {{ ref('user_history') }} using (user_id)
join {{ ref('account_history') }} using (account_id)
```

The adapter renders the list in the materialized-view DDL:

```sql
create materialized view ...
with (
    backfill_order = FIXED(
        "dev"."analytics"."user_history" -> "dev"."analytics"."user_events",
        "dev"."analytics"."account_history" -> "dev"."analytics"."user_events"
    )
)
as ...
```

Each list item is inserted as one RisingWave `FIXED` edge. Before inserting it,
the adapter renders any Jinja inside the string, the same way dbt renders hooks:

- Write `{{ ref('model') }}` inside the quoted string to name an upstream dbt
  model. It is resolved when the DDL is created, so the edge follows the target
  schema and any custom schema or alias of that model.
- Text without Jinja is inserted as written. Use it for relations that dbt does
  not manage, and schema-qualify the name when the relation is outside the
  session search path.

The adapter validates the config shape, while RisingWave validates relation
usage, cycles, and the resulting graph. Keep `ref()` or `source()` calls in the
model query so dbt records the dependency graph. A model named with `ref()` in
an edge must also be referenced in the query.

Do not call `ref()` or `source()` directly in the `backfill_order` config,
outside a quoted string. dbt captures config values during parsing, when those
functions do not yet produce the final upstream relation names:

```sql
-- Wrong: evaluated during parsing
backfill_order=[ref('user_history') ~ ' -> ' ~ ref('user_events')]

-- Right: stored as text and rendered when the DDL is created
backfill_order=["{{ ref('user_history') }} -> {{ ref('user_events') }}"]
```

Set templated edges in the model's `config()` block. dbt renders config values
from YAML files during parsing, where `ref()` is not available.

Current constraints:

- `backfill_order` is a RisingWave technical-preview feature supported only for
  materialized views. Cross-database edges are not supported.
- The option takes effect only when dbt issues `CREATE MATERIALIZED VIEW`, such
  as on the first run, `--full-refresh`, or a zero-downtime rebuild. Changing
  the config alone does not alter an existing materialized view.
- RisingWave can reject a base-table edge when index selection rewrites that
  scan to an index. Until
  [risingwavelabs/risingwave#25755](https://github.com/risingwavelabs/risingwave/issues/25755)
  is fixed, set `enable_index_selection=false` on affected models.
- RisingWave 2.5 through 2.7 do not restore a fixed order after a background DDL
  job restarts. Recovery support was added in RisingWave 2.8 by
  [#24539](https://github.com/risingwavelabs/risingwave/pull/24539) and
  [#24590](https://github.com/risingwavelabs/risingwave/pull/24590).

See RisingWave's
[`CREATE MATERIALIZED VIEW` documentation](https://docs.risingwave.com/sql/commands/sql-create-mv#backfill-behavior-and-controls)
for edge semantics and progress-inspection commands.

### Materialized View Options

Use `materialized_view_options` to add options to the `WITH (...)` clause of
the materialized view's `CREATE MATERIALIZED VIEW` statement. The options apply
to that statement only, unlike native session model configs, which the adapter
emits as `SET` statements before the materialized view and before each index
the model creates.

For example, to limit the materialized view's backfill but not the backfills of
its indexes:

```sql
{{ config(
    materialized='materialized_view',
    materialized_view_options={'backfill_rate_limit': 1000},
    indexes=[{'columns': ['user_id']}]
) }}

select ...
```

Generated SQL:

```sql
create materialized view if not exists ...
with (backfill_rate_limit = 1000)
as ...
;

create index if not exists ... on ... (user_id);
```

With `backfill_rate_limit=1000` as a native session model config instead, the
index backfills would be limited too.

- The value must be a dictionary. Keys are RisingWave option names. Numbers and
  booleans are rendered as written; strings are rendered as quoted literals.
- The adapter does not check option names. RisingWave rejects options it does
  not support for `CREATE MATERIALIZED VIEW`.
- Use the `backfill_order` config for backfill order. When both are set, the
  adapter renders them in one `WITH (...)` clause.
- Like `backfill_order`, the options take effect only when dbt issues
  `CREATE MATERIALIZED VIEW`, such as on the first run, `--full-refresh`, or a
  zero-downtime rebuild. Changing the config alone does not alter an existing
  materialized view; use `ALTER MATERIALIZED VIEW ... SET BACKFILL_RATE_LIMIT = ...`
  for a running backfill.

### Background DDL

`dbt-risingwave` supports opting into RisingWave background DDL for these paths:

- `materialized_view`
- `table`
- `sink`
- index creation triggered by model `indexes` config

Enable it per model:

```sql
{{ config(
    materialized='materialized_view',
    background_ddl=true
) }}

select *
from {{ ref('events') }}
```

Or set it in `dbt_project.yml`:

```yaml
models:
  my_project:
    +background_ddl: true
```

How it works:

- The adapter sets `background_ddl = true` before running supported DDL.
- After submitting the DDL, the adapter issues an object-specific RisingWave
  `WAIT`, such as `WAIT SINK "schema"."sink_name"`. Each configured index is
  awaited by name.
- dbt does not continue to downstream models, hooks, or tests until that object's
  `WAIT` returns.

Requirements:

- Object-specific `WAIT` requires RisingWave v3.0.0 or newer.
- The adapter waits only for the objects created by the current dbt node. Other
  background DDL jobs in the cluster do not block it.

### Secrets

Use `materialized='secret'` to manage a RisingWave secret from a dbt model. The model SQL should be the complete `CREATE SECRET` statement:

```sql
{{ config(materialized='secret') }}

create secret {{ this.identifier }}
with (backend = 'meta')
as '{{ env_var("DBT_RW_KAFKA_PASSWORD") }}'
```

The materialization checks `rw_catalog.rw_secrets` in the target schema. If the secret already exists, normal `dbt run` leaves it unchanged. `dbt run --full-refresh` drops and recreates the secret from the model SQL.

Secrets support dbt grants with RisingWave's `usage` privilege.

Because dbt compiles model SQL into artifacts, prefer `env_var()` or another external secret source rather than hard-coding sensitive values in the project.

### Subscriptions for Cross-Database MVs

Use `materialized='subscription'` to create a RisingWave subscription in the active dbt target database. This is useful for keeping the upstream log store available for cross-database materialized views managed from another target database.

In the upstream dbt project, create the table or materialized view and a subscription model that references it with `ref()`:

```sql
{{ config(
    materialized='subscription',
    retention='1D'
) }}

{{ ref('events') }}
```

The subscription model SQL must render to the table or materialized view being subscribed. Prefer `ref()` so dbt records the dependency and builds the upstream relation first.

In the downstream dbt project, declare the upstream relation as a dbt source so the cross-database reference is tracked in lineage and can vary by environment:

```yaml
sources:
  - name: upstream
    database: upstream_db
    schema: public
    tables:
      - name: events
```

Then create the downstream materialized view from a dbt target connected to the downstream database:

```sql
select *
from {{ source('upstream', 'events') }}
```

The materialization accepts:

| Option | Description |
| --- | --- |
| `schema` | Standard dbt model schema. The subscription is created in this schema. Defaults to the active target schema. |
| `retention` | Retention value for `WITH (retention = ...)`. Defaults to `1D`. |
| `subscription_options` | Extra `WITH` options rendered as `key = 'value'`. |

The subscription materialization intentionally does not switch databases. RisingWave creates subscriptions in the current database, so the correct ownership model is to run subscription models with an upstream dbt target/profile and run downstream cross-database MVs with a downstream target/profile. Use dbt's standard `schema` model config when the subscription should live outside the target schema.

### Index Configuration Changes

`materialized_view`, `table`, and `table_with_connector` support dbt's `on_configuration_change` behavior for index changes.

```sql
{{ config(
    materialized='materialized_view',
    indexes=[{'columns': ['user_id']}],
    on_configuration_change='apply'
) }}

select *
from {{ ref('events') }}
```

Supported values:

| Value | Behavior |
| --- | --- |
| `apply` | Apply index configuration changes. |
| `continue` | Keep going and emit a warning. |
| `fail` | Stop the run with an error. |

### Additive Schema Evolution for `table_with_connector`

`table_with_connector` normally runs the model's raw `CREATE TABLE ... WITH (...)` SQL only when the table does not exist, or when dbt is run with `--full-refresh`. If the table already exists, the adapter does not re-run the connector DDL because that can recreate external connector state.

For additive table changes, the adapter supports a conservative `ALTER TABLE ADD COLUMN` path:

```sql
{{ config(
    materialized='table_with_connector',
    on_schema_change='append_new_columns',
    additive_schema_evolution=[
      {'name': 'source_ts', 'data_type': 'timestamp'},
      {'name': 'score', 'data_type': 'double precision', 'default': '0.0'}
    ]
) }}

CREATE TABLE {{ this }} (
    id int,
    payload jsonb,
    source_ts timestamp,
    score double precision
) WITH (
    appendonly = 'true'
);
```

When the table already exists, dbt checks the configured `additive_schema_evolution` columns against RisingWave's catalog and runs one `ALTER TABLE ... ADD COLUMN` statement for each missing column.

Supported values for `on_schema_change` on `table_with_connector`:

| Value | Behavior |
| --- | --- |
| `ignore` | Default. Keep the existing table schema unchanged. |
| `append_new_columns` | Add missing columns listed in `additive_schema_evolution`. |
| `fail` | Fail if any column listed in `additive_schema_evolution` is missing. |
| `sync_all_columns` | Not supported for `table_with_connector`. |

Column entries support:

| Key | Required | Description |
| --- | --- | --- |
| `name` | Yes | Column name. |
| `data_type` | Yes | RisingWave SQL type used in `ALTER TABLE ADD COLUMN`. |
| `default` | No | SQL expression emitted after `DEFAULT`. |
| `not_null` | No | Emits `NOT NULL`. Must be used with `default`. |
| `quote` | No | Quote the column identifier. |

Limitations:

- The adapter does not infer new columns from the raw `CREATE TABLE` SQL. Configure `additive_schema_evolution` explicitly.
- Only additive columns are supported. Primary-key changes, generated columns, column drops, type changes, connector options, watermark clauses, and table properties are not changed.
- Existing downstream materialized views and sinks continue running, but their output schemas do not automatically include newly added columns. Update downstream dbt models separately when they should consume the new column.
- RisingWave does not support this path for webhook tables.

### Incremental Strategies

`incremental` supports these strategies:

| Strategy | Behavior |
| --- | --- |
| `append` | Default without `unique_key`. Inserts the new rows. |
| `delete+insert` | Default with `unique_key`. Deletes target rows whose key appears in the new rows, then inserts the new rows. Composite keys are compared as row values. |
| `microbatch` | Deletes the target rows inside the batch's `event_time` window, then inserts the batch. Configure `event_time`, `batch_size`, and `begin` as usual for dbt microbatch models; `unique_key` is not required. |

RisingWave has no `MERGE` statement, so `incremental_strategy='merge'` is rejected
before the adapter builds anything.

RisingWave `DELETE` does not accept a target alias. Write `incremental_predicates`
against unqualified target columns, for example `["event_date >= current_date - 7"]`,
rather than `DBT_INTERNAL_DEST.event_date`.

RisingWave has no temporary tables, so each incremental run stages its new rows in a
regular table named `<model>__dbt_tmp<digits>` in the model's schema. The adapter drops
the table right after the incremental statement runs. If a run fails before that, the
model's next run drops the table it left behind.

### Zero-Downtime Rebuilds

`materialized_view` and `view` support swap-based zero-downtime rebuilds. Adapter-managed
`sink` models can use `REPLACE SINK` for zero-downtime cut-over when the model SQL renders
to one upstream relation. Temporary cleanup for views and materialized views is
dependency-safe: if downstream objects still reference the swapped-out temporary object,
cleanup preserves it instead of using `CASCADE`.

```sql
{{ config(
    materialized='materialized_view',
    zero_downtime={'enabled': true}
) }}

select *
from {{ ref('events') }}
```

At runtime, enable the behavior with:

```bash
dbt run --vars 'zero_downtime: true'
```

For full details, see [zero-downtime-rebuilds.md](zero-downtime-rebuilds.md).

## Sink Configuration

The `sink` materialization supports two usage patterns.

### Adapter-Managed Sink DDL

Provide connector settings in model config and let the adapter build the `CREATE SINK` statement:

```sql
{{ config(
    materialized='sink',
    connector='kafka',
    connector_parameters={
      'topic': 'orders',
      'properties.bootstrap.server': '127.0.0.1:9092'
    },
    data_format='plain',
    data_encode='json',
    format_parameters={}
) }}

select *
from {{ ref('orders_mv') }}
```

Supported sink-specific configs:

| Key | Required | Description |
| --- | --- | --- |
| `connector` | Yes | Connector name placed in `WITH (...)`. |
| `connector_parameters` | Yes | Connector properties emitted into `WITH (...)`. |
| `data_format` | No | Sink format used in `FORMAT ...`. |
| `data_encode` | No | Sink encoding used in `ENCODE ...`. |
| `format_parameters` | No | Extra format/encode options emitted inside `FORMAT ... ENCODE ... (...)`. |
| `zero_downtime` | No | Set `{'enabled': true}` to allow an existing sink to be cut over with `REPLACE SINK` when the runtime flag is also enabled. |

Values in `connector_parameters` and `format_parameters` are rendered as string literals,
with embedded single quotes escaped. To reference a RisingWave secret instead, for example
one created with the `secret` materialization, use `{'secret': '<secret name>'}`. The name
may be schema-qualified:

```sql
{{ config(
    materialized='sink',
    connector='kafka',
    connector_parameters={
      'topic': 'orders',
      'properties.bootstrap.server': '127.0.0.1:9092',
      'properties.sasl.mechanism': 'PLAIN',
      'properties.security.protocol': 'SASL_PLAINTEXT',
      'properties.sasl.username': 'dbt',
      'properties.sasl.password': {'secret': 'kafka_password'}
    },
    data_format='plain',
    data_encode='json'
) }}

-- depends_on: {{ ref('kafka_password') }}

select *
from {{ ref('orders_mv') }}
```

This renders `properties.sasl.password = secret kafka_password`. The `depends_on` comment
makes dbt create the secret model before the sink.

Zero-downtime sink replacement requires a RisingWave build containing `REPLACE SINK`
(planned for RisingWave v3.1.0). The current RisingWave implementation accepts only
`REPLACE SINK ... FROM relation`, so the model body must render to one relation rather than
a `SELECT` query:

```sql
{{ config(
    materialized='sink',
    connector='kafka',
    connector_parameters={
      'topic': 'orders',
      'properties.bootstrap.server': '127.0.0.1:9092'
    },
    data_format='plain',
    data_encode='json',
    format_parameters={},
    zero_downtime={'enabled': true}
) }}

{{ ref('orders_mv') }}
```

Run the replacement without `--full-refresh`:

```bash
dbt run --select orders_sink --vars 'zero_downtime: true'
```

Raw sink DDL and query-based `CREATE SINK ... AS SELECT ...` models are not rewritten.
RisingWave also currently rejects replacement for exactly-once sinks, sink-into-table,
auto schema change sinks, and sinks using `since_timestamp`. `REPLACE SINK` starts at the
cut-over barrier with `snapshot=false`; it does not reload historical rows.

### Raw SQL Sink DDL

If `connector` is omitted, the adapter runs the SQL in the model as-is. This is useful when you want full control over the sink statement:

```sql
{{ config(materialized='sink') }}

create sink my_sink
from my_mv
with (
  connector = 'blackhole'
)
```

## Related dbt Configs

The adapter also works with standard dbt configs such as `indexes`, `contract`, `grants`, `unique_key`, and `on_schema_change`. Refer to the dbt docs for the generic semantics; this page focuses on RisingWave-specific behavior.

### Adapter Validation

`dbt-risingwave` emits best-effort warnings for known unsupported or ignored RisingWave-specific model patterns before running adapter-managed DDL. These checks intentionally cover only high-confidence cases that can be identified from model SQL or dbt config without connecting to RisingWave catalog state.

Examples include:

- full `CREATE`, `DROP`, `ALTER`, or `TRUNCATE` statements inside query-based materializations such as `materialized_view`, `table`, `view`, `incremental`, and adapter-managed `sink`
- `retention_seconds` on `CREATE MATERIALIZED VIEW`
- `retention_seconds` on `CREATE SUBSCRIPTION` instead of `retention`
- dbt model config keys that this adapter does not render, such as `retention_seconds` as model config
- subscription-only configs such as `retention` or `subscription_options` on non-`subscription` materializations
- `zero_downtime` on materializations other than `materialized_view`, `view`, and `sink`
- `backfill_order` or `materialized_view_options` on materializations other than materialized views
- PostgreSQL index options `unique` and `type`, which RisingWave ignores

Warnings are enabled by default. Projects can make them fail compilation or disable them:

```yaml
vars:
  risingwave_adapter_validation: warn   # warn, error, or off
```

Use `error` in CI when you want these adapter-specific checks to block the run.
