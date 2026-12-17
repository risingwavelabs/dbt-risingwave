-- The original postgres adapter only queries tables and views without index.
-- But materialize verison includes 'index' type.
-- Here we only query table, view, materialized view and source. (without index and SINK)

{% macro risingwave__render_session_config_value(value) -%}
  {%- if value is boolean -%}
    {{- value | lower -}}
  {%- elif value is number -%}
    {{- value -}}
  {%- else -%}
    {%- set value_str = value | string -%}
    {%- if value_str | lower in ["default", "adaptive"] -%}
      {{- value_str -}}
    {%- else -%}
      '{{- value_str | replace("'", "''") -}}'
    {%- endif -%}
  {%- endif -%}
{%- endmacro %}

{% macro risingwave__native_model_session_settings() -%}
  {{ return([
    "streaming_parallelism",
    "streaming_parallelism_for_backfill",
    "streaming_max_parallelism",
    "streaming_cache_refill_policy",
    "enable_serverless_backfill",
    "backfill_rate_limit",
    "source_rate_limit",
    "sink_rate_limit",
    "streaming_parallelism_for_materialized_view",
    "streaming_parallelism_for_source",
    "streaming_parallelism_for_table",
    "streaming_parallelism_for_sink",
    "streaming_parallelism_for_index",
    "enable_index_selection",
  ]) }}
{%- endmacro %}

{% macro risingwave__render_sql_header() -%}
  {%- set header_parts = [] -%}
  {%- set user_header = config.get("sql_header", none) -%}
  {%- if user_header is not none -%}
    {%- do header_parts.append(user_header) -%}
  {%- endif -%}

  {%- set background_ddl = config.get("background_ddl", none) -%}
  {%- if background_ddl is not none -%}
    {%- do header_parts.append("set background_ddl = " ~ risingwave__render_session_config_value(background_ddl) ~ ";") -%}
  {%- endif -%}

  {%- for setting in risingwave__native_model_session_settings() -%}
    {%- set value = config.get(setting, none) -%}
    {%- if value is not none -%}
      {%- do header_parts.append("set " ~ setting ~ " = " ~ risingwave__render_session_config_value(value) ~ ";") -%}
    {%- endif -%}
  {%- endfor -%}

  {{- header_parts | join("\n") -}}
{%- endmacro %}

{% macro risingwave__render_materialized_view_options() -%}
  {%- set options = [] -%}

  {%- set backfill_order = config.get("backfill_order", none) -%}
  {%- if backfill_order is not none -%}
    {%- if backfill_order is string
        or backfill_order is mapping
        or backfill_order is not sequence
        or backfill_order | length == 0 -%}
      {{ exceptions.raise_compiler_error(
        "`backfill_order` must be a non-empty list of RisingWave FIXED backfill edges, "
        ~ "for example [`schema.dim -> schema.fact`]."
      ) }}
    {%- endif -%}

    {%- set edges = [] -%}
    {%- for edge in backfill_order -%}
      {%- set rendered_edge = render(edge) | trim if edge is string else "" -%}
      {%- if rendered_edge == "" -%}
        {{ exceptions.raise_compiler_error(
          "Each `backfill_order` entry must be a non-empty string containing a RisingWave "
          ~ "backfill edge; invalid entry at position " ~ loop.index ~ "."
        ) }}
      {%- endif -%}
      {%- do edges.append(rendered_edge) -%}
    {%- endfor -%}
    {%- do options.append("backfill_order = FIXED(" ~ edges | join(", ") ~ ")") -%}
  {%- endif -%}

  {%- set materialized_view_options = config.get("materialized_view_options", none) -%}
  {%- if materialized_view_options is not none -%}
    {%- if materialized_view_options is not mapping -%}
      {{ exceptions.raise_compiler_error(
        "`materialized_view_options` must be a dictionary of RisingWave CREATE MATERIALIZED VIEW "
        ~ "WITH options, for example {'backfill_rate_limit': 1000}."
      ) }}
    {%- endif -%}
    {%- for key, value in materialized_view_options.items() -%}
      {%- if key is not string or not modules.re.fullmatch("[A-Za-z_][A-Za-z0-9_.]*", key) -%}
        {{ exceptions.raise_compiler_error(
          "`materialized_view_options` keys must be RisingWave option names; invalid key: `" ~ key ~ "`."
        ) }}
      {%- endif -%}
      {%- if key | lower == "backfill_order" -%}
        {{ exceptions.raise_compiler_error(
          "Set `backfill_order` with the `backfill_order` model config, not in `materialized_view_options`."
        ) }}
      {%- endif -%}
      {%- if value is boolean -%}
        {%- do options.append(key ~ " = " ~ (value | lower)) -%}
      {%- elif value is number -%}
        {%- do options.append(key ~ " = " ~ value) -%}
      {%- elif value is string -%}
        {%- do options.append(key ~ " = '" ~ value | replace("'", "''") ~ "'") -%}
      {%- else -%}
        {{ exceptions.raise_compiler_error(
          "`materialized_view_options` value for `" ~ key ~ "` must be a string, number or boolean."
        ) }}
      {%- endif -%}
    {%- endfor -%}
  {%- endif -%}

  {%- if options | length == 0 -%}
    {{- return("") -}}
  {%- endif -%}

  with ({{ options | join(", ") }})
{%- endmacro %}

{% macro risingwave__list_relations_without_caching(schema_relation) %}
  {% call statement('list_relations_without_caching', fetch_result=True) -%}
    with rw_schema_relations as (
      select
        '{{ schema_relation.database }}' as database,
        rw_relations.name as name,
        rw_schemas.name as schema,
        case
          when relation_type = 'materialized view' then 'materialized_view'
          else relation_type
        end as type
      from rw_relations
      join rw_schemas on schema_id = rw_schemas.id
      where rw_schemas.name not in ('rw_catalog', 'information_schema', 'pg_catalog')
        and relation_type in ('table', 'view', 'source', 'sink', 'subscription', 'materialized view', 'index')
        and rw_schemas.name = '{{ schema_relation.schema }}'
    ),
    rw_schema_functions as (
      select
        '{{ schema_relation.database }}' as database,
        rw_functions.name as name,
        rw_schemas.name as schema,
        'function' as type
      from rw_functions
      join rw_schemas on rw_functions.schema_id = rw_schemas.id
      where rw_schemas.name not in ('rw_catalog', 'information_schema', 'pg_catalog')
        and rw_schemas.name = '{{ schema_relation.schema }}'
      group by database, name, schema
      having count(*) = 1
    )
    select database, name, schema, type
    from rw_schema_relations
    union all
    select database, name, schema, type
    from rw_schema_functions
  {% endcall %}
  {{ return(load_result('list_relations_without_caching').table) }}
{% endmacro %}

{% macro risingwave__get_relation_without_caching(relation) %}
  {% set catalog_relations = risingwave__list_relations_without_caching(relation) %}
  {% for catalog_relation in catalog_relations %}
    {% if catalog_relation[1] == relation.identifier %}
      {{ return(api.Relation.create(
          database=catalog_relation[0],
          identifier=catalog_relation[1],
          schema=catalog_relation[2],
          type=catalog_relation[3]
      )) }}
    {% endif %}
  {% endfor %}
  {{ return(none) }}
{% endmacro %}

{% macro risingwave__create_schema(relation) -%}
  {% if relation.database -%}
    {{ adapter.verify_database(relation.database) }}
  {%- endif -%}

  {%- set schema_owner = none -%}
  {%- if config is defined -%}
    {%- set configured_owner = config.get("schema_authorization", none) -%}
    {%- if configured_owner is not none and configured_owner | trim != "" -%}
      {%- set schema_owner = configured_owner -%}
    {%- endif -%}
  {%- endif -%}

  {%- call statement('create_schema') -%}
    create schema if not exists {{ relation.without_identifier().include(database=False) }}
    {%- if schema_owner %}
      authorization {{ adapter.quote(schema_owner) }}
    {%- endif %}
  {%- endcall -%}
{% endmacro %}

{% macro risingwave__ensure_schema_authorization(relation) -%}
  {%- set configured_owner = config.get("schema_authorization", none) -%}
  {%- if configured_owner is not none and configured_owner | trim != "" -%}
    {%- call statement('alter_schema_owner') -%}
      alter schema {{ relation.without_identifier().include(database=False) }}
      owner to {{ adapter.quote(configured_owner) }}
    {%- endcall -%}
  {%- endif -%}
{% endmacro %}

{% macro risingwave__get_columns_in_relation(relation) -%}
  {% call statement('get_columns_in_relation', fetch_result=True) %}
      select
          column_name,
          data_type,
          null as character_maximum_length,
          null as numeric_precision,
          null as numeric_scale

      from {{ relation.information_schema('columns') }}
      where table_name = '{{ relation.identifier }}'
        {% if relation.schema %}
        and table_schema = '{{ relation.schema }}'
        {% endif %}
      order by ordinal_position

  {% endcall %}
  {% set table = load_result('get_columns_in_relation').table %}
  {{ return(sql_convert_columns_in_relation(table)) }}
{% endmacro %}

{% macro risingwave__alter_relation_comment(relation, comment) %}
  {# RisingWave uses COMMENT ON TABLE for all relation types including materialized views.
     RisingWave does not support dollar-quoting, so we use single-quote escaping. #}
  comment on table {{ relation }} is '{{ comment | replace("'", "''") }}';
{% endmacro %}

{% macro risingwave__alter_column_comment(relation, column_dict) %}
  {# RisingWave only supports schema.table.column (3-part), not database.schema.table.column (4-part) #}
  {% set existing_columns = adapter.get_columns_in_relation(relation) | map(attribute="name") | list %}
  {% for column_name in column_dict if (column_name in existing_columns) %}
    {% set comment = column_dict[column_name]["description"] %}
    {% set col_ref = adapter.quote(column_name) if column_dict[column_name]['quote'] else column_name %}
    comment on column "{{ relation.schema }}"."{{ relation.identifier }}".{{ col_ref }} is '{{ comment | replace("'", "''") }}';
  {% endfor %}
{% endmacro %}

{% macro risingwave__get_index_name(name, columns) -%}
    {{ return("__dbt_index_{}_{}".format(name, "_".join(columns))) }}
{% endmacro %}

{% macro risingwave__get_create_index_sql(relation, index_dict) -%}
  {{ risingwave__render_sql_header() }}

  {%- set index_config = adapter.parse_index({"columns": index_dict.get("columns", [])}) -%}
  {%- set comma_separated_columns = ", ".join(index_config.columns) -%}
  {%- set index_name = risingwave__get_index_name(relation.identifier, index_config.columns) -%}

  create index if not exists
  "{{ index_name }}"
  on {{ relation }}
  ({{ comma_separated_columns }})
  {%- if index_dict.get('include', []) | length > 0 %}
  include ({{ ", ".join(index_dict.get('include', [])) }})
  {%- endif %}
  {%- if index_dict.get('distributed_by', []) | length > 0 %}
  distributed by ({{ ", ".join(index_dict.get('distributed_by', [])) }})
  {%- endif %};
{%- endmacro %}

{%- macro risingwave__get_drop_index_sql(relation, index_name) -%}
    {%- set db_name = relation.database -%}
    {%- set schema_name = relation.schema -%}

    drop index if exists
     "{{ db_name }}"."{{ schema_name }}"."{{ index_name }}";
{%- endmacro -%}

{%- macro risingwave__get_rename_index_sql(relation, old_index_name, new_index_name) -%}
    {%- set db_name = relation.database -%}
    {%- set schema_name = relation.schema -%}

    alter index
     "{{ db_name }}"."{{ schema_name }}"."{{ old_index_name }}"
    rename to "{{ new_index_name }}";
{%- endmacro -%}

{%- macro risingwave__handoff_zero_downtime_indexes(staged_relation, target_relation) -%}
  {%- set index_configs = config.get('indexes', []) -%}
  {%- set target_identifier = target_relation.identifier -%}
  {%- set target_schema_literal = target_relation.schema | replace("'", "''") -%}
  {%- set temp_prefix = target_relation.identifier ~ "_dbt_zero_down_tmp_" -%}

  {% for index_dict in index_configs %}
    {%- set index_config = adapter.parse_index({"columns": index_dict.get("columns", [])}) -%}
    {%- set canonical_name = risingwave__get_index_name(target_relation.identifier, index_config.columns) -%}
    {%- set staged_name = risingwave__get_index_name(staged_relation.identifier, index_config.columns) -%}
    {%- set retired_name = "__dbt_retired_index_{}_{}".format(staged_relation.identifier, loop.index) -%}
    {%- set canonical_name_literal = canonical_name | replace("'", "''") -%}
    {%- set result_name = 'zero_downtime_canonical_index_' ~ loop.index -%}

    {# A failed prior run may have left the canonical name on an older temp MV. #}
    {% call statement(result_name, fetch_result=True) -%}
      select t.relname as parent_name
      from pg_index ix
      join pg_class i on i.oid = ix.indexrelid
      join pg_class t on t.oid = ix.indrelid
      join pg_namespace n on n.oid = t.relnamespace
      where n.nspname = '{{ target_schema_literal }}'
        and i.relname = '{{ canonical_name_literal }}'
        and ix.indisprimary = false
    {%- endcall %}

    {%- set canonical_index = load_result(result_name).table -%}
    {% if canonical_index is not none and canonical_index.rows | length > 0 %}
      {%- set canonical_parent = canonical_index.rows[0][0] -%}
      {% if canonical_parent == target_identifier %}
        {{ exceptions.raise_compiler_error(
          "Cannot promote staged index " ~ staged_name ~ " because " ~ canonical_name
          ~ " is already attached to target relation " ~ target_relation
        ) }}
      {% elif not canonical_parent.startswith(temp_prefix) %}
        {{ exceptions.raise_compiler_error(
          "Cannot promote staged index " ~ staged_name ~ " because " ~ canonical_name
          ~ " is owned by unrelated relation " ~ canonical_parent
        ) }}
      {% endif %}

      {% call statement('retire_zero_downtime_index_' ~ loop.index) -%}
        {{ risingwave__get_rename_index_sql(target_relation, canonical_name, retired_name) }}
      {%- endcall %}
    {% endif %}

    {% call statement('promote_zero_downtime_index_' ~ loop.index) -%}
      {{ risingwave__get_rename_index_sql(target_relation, staged_name, canonical_name) }}
    {%- endcall %}
  {% endfor %}
{%- endmacro -%}

{% macro risingwave__drop_relation(relation) -%}
  {% call statement('drop_relation') -%}
    {% if relation.type == 'view' %}
      drop view if exists {{ relation }} cascade
    {% elif relation.type == 'table' %}
      drop table if exists {{ relation }} cascade
    {% elif relation.type == 'materializedview' %}
      drop materialized view if exists {{ relation }} cascade
    {% elif relation.type == 'materialized_view' %}
      drop materialized view if exists {{ relation }} cascade
    {% elif relation.type == 'source' %}
      drop source if exists {{ relation }} cascade
    {% elif relation.type == 'sink' %}
      drop sink if exists {{ relation }} cascade
    {% elif relation.type == 'secret' %}
      drop secret if exists {{ relation }} cascade
    {% elif relation.type == 'subscription' %}
      drop subscription if exists {{ relation }} cascade
    {% elif relation.type == 'function' %}
      drop function if exists {{ relation }}
    {% endif %}
  {%- endcall %}
{% endmacro %}

{%- macro risingwave__list_relation_dependents(relation) -%}
  {%- set relation_schema = relation.schema | replace("'", "''") -%}
  {%- set relation_identifier = relation.identifier | replace("'", "''") -%}
  {#- `rw_relations.relation_type` spells materialized views with a space. -#}
  {%- set relation_type = 'materialized view'
      if relation.type in ['materialized_view', 'materializedview']
      else relation.type | replace("'", "''") -%}

  {% call statement('list_relation_dependents', fetch_result=True) -%}
    select distinct
      coalesce(dependent_relation.relation_type, 'object') as dependent_type,
      coalesce(
        dependent_schema.name || '.' || dependent_relation.name,
        'id ' || rw_depend.objid::varchar
      ) as dependent_name
    from rw_catalog.rw_depend
    join rw_catalog.rw_relations referenced_relation
      on rw_depend.refobjid = referenced_relation.id
    join rw_catalog.rw_schemas referenced_schema
      on referenced_relation.schema_id = referenced_schema.id
    left join rw_catalog.rw_relations dependent_relation
      on rw_depend.objid = dependent_relation.id
    left join rw_catalog.rw_schemas dependent_schema
      on dependent_relation.schema_id = dependent_schema.id
    where referenced_schema.name = '{{ relation_schema }}'
      and referenced_relation.name = '{{ relation_identifier }}'
      and referenced_relation.relation_type = '{{ relation_type }}'
      -- Indexes are owned by their parent relation and are dropped with it.
      and (
        dependent_relation.relation_type is null
        or dependent_relation.relation_type != 'index'
      )
    order by dependent_name
  {%- endcall %}

  {%- set result_table = load_result('list_relation_dependents').table -%}
  {%- set dependents = [] -%}
  {%- if result_table is not none -%}
    {%- for row in result_table.rows -%}
      {%- do dependents.append(row[0] ~ ' ' ~ row[1]) -%}
    {%- endfor -%}
  {%- endif -%}
  {{ return(dependents) }}
{%- endmacro %}

{%- macro risingwave__table_has_connector(relation) -%}
  {%- set relation_schema = relation.schema | replace("'", "''") -%}
  {%- set relation_identifier = relation.identifier | replace("'", "''") -%}

  {% call statement('table_has_connector', fetch_result=True) -%}
    select exists (
      select 1
      from rw_catalog.rw_sources
      join rw_catalog.rw_tables
        on rw_sources.associated_table_id = rw_tables.id
      join rw_catalog.rw_schemas
        on rw_tables.schema_id = rw_schemas.id
      where rw_schemas.name = '{{ relation_schema }}'
        and rw_tables.name = '{{ relation_identifier }}'
    ) as has_connector
  {%- endcall %}

  {%- set result_table = load_result('table_has_connector').table -%}
  {%- if result_table is none or result_table.rows | length == 0 -%}
    {{ return(false) }}
  {%- endif -%}
  {{ return(result_table.rows[0][0]) }}
{%- endmacro %}

{#-
  Called by the view, materialized view, and table materializations when the
  run is neither a full refresh nor a zero-downtime rebuild. If a relation with
  the model's name exists with a different type, the model's materialization
  changed: drop the old relation without CASCADE so the caller creates the new
  one. Objects that hold ingested data or external state (tables with a
  connector, sources, sinks, ...) and relations with dependents are never
  dropped implicitly. Returns the relation the caller should treat as existing,
  or none once the old relation has been dropped.
-#}
{%- macro risingwave__replace_relation_of_other_type(old_relation, target_relation) -%}
  {%- if old_relation is none -%}
    {{ return(none) }}
  {%- endif -%}

  {#- Relations created by older adapter versions report `materializedview`. -#}
  {%- set old_type = 'materialized_view' if old_relation.type == 'materializedview' else old_relation.type -%}
  {%- set target_type = 'materialized_view' if target_relation.type == 'materializedview' else target_relation.type -%}
  {%- if old_type == target_type -%}
    {{ return(old_relation) }}
  {%- endif -%}

  {%- set old_description = old_type | replace('_', ' ') -%}
  {%- set target_description = target_type | replace('_', ' ') -%}

  {%- set holds_state = old_type not in ['view', 'materialized_view', 'table'] -%}
  {%- if old_type == 'table' and risingwave__table_has_connector(old_relation) -%}
    {%- set holds_state = true -%}
    {%- set old_description = 'table with a connector' -%}
  {%- endif -%}
  {%- if holds_state -%}
    {{ exceptions.raise_compiler_error(
      "Cannot materialize " ~ target_relation ~ " as a " ~ target_description
      ~ ": it already exists as a " ~ old_description
      ~ ", which dbt-risingwave does not replace automatically because it holds ingested data or external state."
      ~ " Drop it manually, or rerun with --full-refresh to drop it and its dependents with CASCADE."
    ) }}
  {%- endif -%}

  {%- set dependents = risingwave__list_relation_dependents(old_relation) -%}
  {%- if dependents | length > 0 -%}
    {{ exceptions.raise_compiler_error(
      "Cannot change " ~ target_relation ~ " from a " ~ old_description ~ " to a " ~ target_description
      ~ " because other objects depend on it: " ~ dependents | join(', ')
      ~ ". dbt-risingwave does not drop dependents implicitly. Drop or rebuild them first,"
      ~ " or rerun with --full-refresh to drop them with CASCADE."
    ) }}
  {%- endif -%}

  {{ log("Replacing " ~ old_description ~ " " ~ old_relation ~ " with a " ~ target_description ~ " because the model's materialization changed.", info=True) }}
  {% call statement('drop_relation_for_materialization_change') -%}
    drop {{ old_description }} {{ old_relation }}
  {%- endcall %}
  {% do adapter.cache_dropped(old_relation) %}
  {{ return(none) }}
{%- endmacro %}

{#-
  Drops regular tables left behind by earlier failed incremental runs of the same model.
  Temp relations are named `<identifier>__dbt_tmp<digits>` (dbt-postgres appends the
  time of day), so leftovers share the current temp relation's name up to the digits.
-#}
{%- macro risingwave__drop_stale_temp_tables(temp_relation) -%}
  {%- set name_prefix = modules.re.sub('[0-9]+$', '', temp_relation.identifier) -%}
  {%- set stale_name_pattern = modules.re.escape(name_prefix) ~ '[0-9]+' -%}

  {% call statement('list_stale_temp_tables', fetch_result=True) -%}
    select rw_tables.name
    from rw_catalog.rw_tables
    join rw_catalog.rw_schemas on rw_tables.schema_id = rw_schemas.id
    where rw_schemas.name = '{{ temp_relation.schema | replace("'", "''") }}'
      and starts_with(rw_tables.name, '{{ name_prefix | replace("'", "''") }}')
  {%- endcall %}

  {%- set result_table = load_result('list_stale_temp_tables').table -%}
  {%- if result_table is not none -%}
    {%- for row in result_table.rows -%}
      {%- if modules.re.fullmatch(stale_name_pattern, row[0]) and row[0] != temp_relation.identifier -%}
        {%- set stale_relation = temp_relation.incorporate(path={"identifier": row[0]}, type='table') -%}
        {{ log("Dropping temp table " ~ stale_relation ~ " left behind by an earlier failed run.", info=True) }}
        {% call statement('drop_stale_temp_table') -%}
          drop table if exists {{ stale_relation }}
        {%- endcall %}
      {%- endif -%}
    {%- endfor -%}
  {%- endif -%}
{%- endmacro %}

{% macro risingwave__create_view_as(relation, sql) -%}
    {{ risingwave__render_sql_header() }}

  create view if not exists {{ relation }}
    {% set contract_config = config.get('contract') %}
    {% if contract_config.enforced %}
      {{ get_assert_columns_equivalent(sql) }}
    {%- endif %}
  as {{ sql }}
  ;
{%- endmacro %}

{# Dispatch-compatible alias (dbt 1.8+) #}
{% macro risingwave__get_create_view_as_sql(relation, sql) -%}
    {{ risingwave__create_view_as(relation, sql) }}
{%- endmacro %}

{% macro risingwave__create_table_as(temporary, relation, sql) -%}
    {# RisingWave does not support temporary tables; the flag is accepted but ignored. #}
    {{ risingwave__render_sql_header() }}

  create table if not exists {{ relation }}
    {% set contract_config = config.get('contract') %}
    {% if contract_config.enforced %}
      {{ get_assert_columns_equivalent(sql) }}
    {%- endif %}
  as {{ sql }}
  ;
{%- endmacro %}

{# Dispatch-compatible alias (dbt 1.8+) #}
{% macro risingwave__get_create_table_as_sql(temporary, relation, compiled_code) -%}
    {{ risingwave__create_table_as(temporary, relation, compiled_code) }}
{%- endmacro %}

{% macro risingwave__create_materialized_view_as(relation, sql) -%}
    {{ risingwave__render_sql_header() }}

  create materialized view if not exists {{ relation }}
    {% set contract_config = config.get('contract') %}
    {% if contract_config.enforced %}
      {{ get_assert_columns_equivalent(sql) }}
    {%- endif %}
    {{ risingwave__render_materialized_view_options() }}
  as {{ sql }}
  ;
{%- endmacro %}

{# Dispatch-compatible alias (dbt 1.8+) #}
{% macro risingwave__get_create_materialized_view_as_sql(relation, sql) -%}
    {{ risingwave__create_materialized_view_as(relation, sql) }}
{%- endmacro %}

{% macro risingwave__replace_sink_from_relation(sql, connector) -%}
    {%- if connector is none -%}
        {{ exceptions.raise_compiler_error(
            "Zero downtime sink replacement is only supported for adapter-managed sinks with `connector` configured. "
            ~ "Raw sink DDL cannot be safely rewritten from CREATE SINK to REPLACE SINK."
        ) }}
    {%- endif -%}

    {%- set from_relation = (sql | default('', true)) | trim -%}
    {%- if from_relation == '' or from_relation.split() | length != 1 -%}
        {{ exceptions.raise_compiler_error(
            "Zero downtime sink replacement currently requires model SQL that renders to one upstream relation, "
            ~ "for example `{{ ref('orders_mv') }}`. RisingWave REPLACE SINK does not support AS query yet."
        ) }}
    {%- endif -%}

    {{ return(from_relation) }}
{%- endmacro %}


{% macro risingwave__sql_is_query(sql) -%}
  {#- Decide between `CREATE SINK ... AS <query>` and `CREATE SINK ... FROM <relation>`
      from the first keyword, so relation names that merely contain "select"
      (for example `selected_orders`) still render as FROM. -#}
  {%- set body = modules.re.sub("^(?:\\s+|--[^\\n]*|/\\*.*?\\*/)*", "", sql | default("", true), flags=modules.re.S) -%}
  {{ return(modules.re.match("(?i)(?:select|with|values)\\b|\\(", body) is not none) }}
{%- endmacro %}

{#-
  Renders one sink option value. Plain values become string literals with embedded quotes
  escaped. `{'secret': '<name>'}` (optionally `<schema>.<name>`) references a RisingWave
  secret instead, for example a password stored with the `secret` materialization.
-#}
{%- macro risingwave__sink_option_value(key, value) -%}
  {%- if value is mapping -%}
    {%- set secret_name = value.get('secret') -%}
    {%- if value | length != 1 or secret_name is not string
          or not modules.re.fullmatch('[A-Za-z_][A-Za-z0-9_]*(\\.[A-Za-z_][A-Za-z0-9_]*)?', secret_name) -%}
      {{ exceptions.raise_compiler_error(
        "Invalid value for sink option `" ~ key ~ "`: use a plain value, or {'secret': '<secret name>'}"
        ~ " with an optionally schema-qualified secret name, to reference a RisingWave secret."
      ) }}
    {%- endif -%}
    secret {{ secret_name }}
  {%- else -%}
    '{{ value | string | replace("'", "''") }}'
  {%- endif -%}
{%- endmacro %}

{% macro risingwave__sink_ddl(relation, sql, replace_existing=false, from_relation=none) -%}
    {{ risingwave__render_sql_header() }}

    {%- set _format_parameters = config.get("format_parameters") -%}
    {%- set data_format = config.get("data_format") -%}
    {%- set data_encode = config.get("data_encode") -%}

    {%- set _connector_parameters = config.require("connector_parameters") -%}
    {%- set connector = config.require("connector") -%}

    {% if replace_existing -%}
    replace sink {{ relation }}
        from {{ from_relation }}
    {%- else -%}
    create sink if not exists {{ relation }}
      {% if risingwave__sql_is_query(sql) -%}
        as {{ sql }}
      {%- else -%}
        from {{ sql }}
      {%- endif %}
    {%- endif %}
    with (
          connector = {{ risingwave__sink_option_value('connector', connector) }},
          {%- for key, value in _connector_parameters.items() %}
          {{ key }} = {{ risingwave__sink_option_value(key, value) }}
          {%- if not loop.last -%},{%- endif -%}
          {% endfor %}
      )
    {% if _format_parameters and data_format and data_encode -%}
    format {{ data_format }} encode {{ data_encode }} (
    {%- for key, value in _format_parameters.items() %}
          {{ key }} = {{ risingwave__sink_option_value(key, value) }}
          {%- if not loop.last -%},{%- endif -%}
          {% endfor %}
    )
    {%- endif -%}
    ;
{%- endmacro %}


{% macro risingwave__create_sink(relation, sql) -%}
    {{ risingwave__sink_ddl(relation, sql) }}
{%- endmacro %}


{% macro risingwave__replace_sink(relation, from_relation) -%}
    {{ risingwave__sink_ddl(relation, none, replace_existing=true, from_relation=from_relation) }}
{%- endmacro %}

{% macro risingwave__create_subscription(relation, sql) -%}
    {{ risingwave__render_sql_header() }}

    {%- set from_relation = sql | trim -%}
    {%- if from_relation == "" -%}
      {{ exceptions.raise_compiler_error("`subscription` materialization requires model SQL that renders to a relation, for example a ref() or source() call.") }}
    {%- endif -%}
    {%- set retention = config.get("retention", "1D") -%}
    {%- set subscription_options = config.get("subscription_options", {}) -%}
    {%- if subscription_options is none -%}
      {%- set subscription_options = {} -%}
    {%- endif -%}
    {%- if subscription_options is not mapping -%}
      {{ exceptions.raise_compiler_error("`subscription_options` must be a dictionary of RisingWave CREATE SUBSCRIPTION WITH options.") }}
    {%- endif -%}

    create subscription if not exists {{ relation }}
    from {{ from_relation }}
    with (
      retention = '{{ retention }}'
      {%- for key, value in subscription_options.items() -%}
        , {{ key }} = '{{ value }}'
      {%- endfor -%}
    );
{%- endmacro %}

{% macro risingwave__run_sql(sql) -%}
  {% set contract_config = config.get('contract') %}
  {% if contract_config.enforced %}
    {{exceptions.warn("Model contracts cannot be enforced for source, table_with_connector, sink and subscription")}}
  {%- endif %}
  {{ risingwave__render_sql_header() }}
  {{ sql }};
{%- endmacro %}

{%- macro risingwave__update_indexes_on_materialized_view(relation, index_changes) -%}
    {{- log("Applying UPDATE INDEXES to: " ~ relation) -}}

    {%- for _index_change in index_changes -%}
        {%- set _index = _index_change.context -%}

        {%- if _index_change.action == "drop" -%}

            {{ risingwave__get_drop_index_sql(relation, _index.name) }};

        {%- elif _index_change.action == "create" -%}

            {{ risingwave__get_create_index_sql(relation, _index.as_node_config) }}

        {%- endif -%}

    {%- endfor -%}

{%- endmacro -%}

{% macro risingwave__get_show_indexes_sql(relation) %}
    with index_info as (
    select
        i.relname                                   as name,
        a.attname                                   as attname,
        array_position(ix.indkey, a.attnum)         as ord
    from pg_index ix
    join pg_class i
        on i.oid = ix.indexrelid
    join pg_class t
        on t.oid = ix.indrelid
    join pg_namespace n
        on n.oid = t.relnamespace
    join pg_attribute a
        on a.attrelid = t.oid
        and a.attnum = ANY(ix.indkey)
        -- Only include the first indnkeyatts columns (the actual index key columns)
        -- The rest are implicit INCLUDE columns in RisingWave
        and array_position(ix.indkey, a.attnum) <= ix.indnkeyatts
    where t.relname = '{{ relation.identifier }}'
      and n.nspname = '{{ relation.schema }}'
      and t.relkind in ('r', 'm')
      and ix.indisprimary = false
    )
    select name, array_to_string(array_agg(attname order by ord), ',') as column_names from index_info
    group by name
    order by name;
{% endmacro %}

{% macro risingwave__execute_no_op(target_relation) %}
    {% do store_raw_result(
        name="main",
        message="skip " ~ target_relation,
        code="skip",
        rows_affected="-1"
    ) %}
{% endmacro %}

{% macro risingwave__background_ddl_enabled() %}
  {{ return(config.get("background_ddl", false)) }}
{% endmacro %}

{% macro risingwave__wait_for_background_ddl(relation, relation_type=none, identifier=none) %}
  {% if not risingwave__background_ddl_enabled() %}
    {{ return("") }}
  {% endif %}

  {%- set relation_type = relation_type if relation_type is not none else relation.type -%}
  {%- set wait_keywords = {
    'table': 'TABLE',
    'materialized_view': 'MATERIALIZED VIEW',
    'sink': 'SINK',
    'index': 'INDEX'
  } -%}
  {%- set wait_keyword = wait_keywords.get(relation_type | lower) -%}
  {% if wait_keyword is none %}
    {{ exceptions.raise_compiler_error(
      "Cannot wait for unsupported background DDL relation type: " ~ relation_type
    ) }}
  {% endif %}

  {%- set wait_relation = relation -%}
  {% if identifier is not none %}
    {%- set wait_relation = relation.replace_path(identifier=identifier) -%}
  {% endif %}
  {% do run_query('WAIT ' ~ wait_keyword ~ ' ' ~ wait_relation.include(database=False)) %}
{% endmacro %}

{% macro risingwave__wait_for_replace_sink(relation) %}
  {# RisingWave forces replacement sinks to background creation for recovery safety. #}
  {% do run_query('WAIT SINK ' ~ relation.include(database=False)) %}
{% endmacro %}

{% macro risingwave__wait_for_background_indexes(relation) %}
  {% if not risingwave__background_ddl_enabled() %}
    {{ return("") }}
  {% endif %}

  {%- set index_configs = config.get('indexes', []) -%}
  {% for index_dict in index_configs %}
    {%- set index_config = adapter.parse_index({"columns": index_dict.get("columns", [])}) -%}
    {%- set index_name = risingwave__get_index_name(relation.identifier, index_config.columns) -%}
    {% do risingwave__wait_for_background_ddl(relation, 'index', index_name) %}
  {% endfor %}
{% endmacro %}

{% macro risingwave__wait_for_background_index_changes(relation, index_changes) %}
  {% if not risingwave__background_ddl_enabled() %}
    {{ return("") }}
  {% endif %}

  {% for index_change in index_changes %}
    {% if index_change.action == 'create' %}
      {%- set index_dict = index_change.context.as_node_config -%}
      {%- set index_config = adapter.parse_index({"columns": index_dict.get("columns", [])}) -%}
      {%- set index_name = risingwave__get_index_name(relation.identifier, index_config.columns) -%}
      {% do risingwave__wait_for_background_ddl(relation, 'index', index_name) %}
    {% endif %}
  {% endfor %}
{% endmacro %}

{% macro risingwave__handle_on_configuration_change(old_relation, target_relation) %}
    {#
    This macro is used to handle the `on_configuration_change` configuration option.
    It works both for `table_with_connector`, `table` and `materialized_view` materializations.
    #}

    {% set on_configuration_change = config.get('on_configuration_change', "continue") %}
    {% set configuration_changes = get_materialized_view_configuration_changes(old_relation, config) %}

    {% if configuration_changes is none %}
      -- do nothing
      {{ risingwave__execute_no_op(target_relation) }}
    {% elif on_configuration_change == 'apply' %}
      {% call statement('main') -%}
        {{ risingwave__update_indexes_on_materialized_view(target_relation, configuration_changes.indexes) }}
      {%- endcall %}
      {{ risingwave__wait_for_background_index_changes(target_relation, configuration_changes.indexes) }}
    {% elif on_configuration_change == 'continue' %}
        -- do nothing but a warning
        {{ exceptions.warn("Configuration changes were identified and `on_configuration_change` was set to `continue` for {}".format(target_relation)) }}
        {{ risingwave__execute_no_op(target_relation) }}
    {% elif on_configuration_change == 'fail' %}
        {{ exceptions.raise_fail_fast_error("Configuration changes were identified and `on_configuration_change` was set to `fail` for {}".format(target_relation)) }}
    {% else %}
        -- this only happens if the user provides a value other than `apply`, 'continue', 'fail'
        {{ exceptions.raise_compiler_error("Unexpected configuration scenario") }}
    {% endif %}
{% endmacro %}

{% macro risingwave__validate_table_with_connector_on_schema_change(on_schema_change) %}
  {% if on_schema_change is none %}
    {{ return("ignore") }}
  {% elif on_schema_change in ["ignore", "append_new_columns", "fail"] %}
    {{ return(on_schema_change) }}
  {% elif on_schema_change == "sync_all_columns" %}
    {{ exceptions.raise_compiler_error("`table_with_connector` does not support `on_schema_change='sync_all_columns'`. Use `append_new_columns` for additive changes or run explicit RisingWave DDL for non-additive changes.") }}
  {% else %}
    {{ exceptions.raise_compiler_error("Invalid `on_schema_change` value for `table_with_connector`: " ~ on_schema_change) }}
  {% endif %}
{% endmacro %}

{% macro risingwave__get_table_with_connector_additive_columns() %}
  {% set additive_columns = config.get("additive_schema_evolution", none) %}

  {# Alias in case users prefer a materialization-specific config name. #}
  {% if additive_columns is none %}
    {% set additive_columns = config.get("table_with_connector_add_columns", []) %}
  {% endif %}

  {% if additive_columns is mapping %}
    {% set additive_columns = additive_columns.get("columns", []) %}
  {% endif %}

  {% if additive_columns is string %}
    {{ exceptions.raise_compiler_error("`additive_schema_evolution` must be a list of column definitions, not a string.") }}
  {% endif %}

  {{ return(additive_columns) }}
{% endmacro %}

{% macro risingwave__render_table_with_connector_add_column(column_config) -%}
  {% if column_config is not mapping %}
    {{ exceptions.raise_compiler_error("Each `additive_schema_evolution` entry must be a dictionary with `name` and `data_type`.") }}
  {% endif %}

  {% set column_name = column_config.get("name", none) %}
  {% set data_type = column_config.get("data_type", column_config.get("type", none)) %}
  {% set default_expr = column_config.get("default", none) %}
  {% set not_null = column_config.get("not_null", false) %}

  {% if column_name is none or column_name | trim == "" %}
    {{ exceptions.raise_compiler_error("Each `additive_schema_evolution` entry must include a non-empty `name`.") }}
  {% endif %}

  {% if data_type is none or data_type | trim == "" %}
    {{ exceptions.raise_compiler_error("`additive_schema_evolution` column `" ~ column_name ~ "` must include `data_type`.") }}
  {% endif %}

  {% if column_config.get("primary_key", false) %}
    {{ exceptions.raise_compiler_error("`table_with_connector` additive schema evolution cannot add primary-key columns: " ~ column_name) }}
  {% endif %}

  {% if column_config.get("generated", false) %}
    {{ exceptions.raise_compiler_error("`table_with_connector` additive schema evolution cannot add generated columns: " ~ column_name) }}
  {% endif %}

  {% if not_null and default_expr is none %}
    {{ exceptions.raise_compiler_error("`table_with_connector` additive schema evolution cannot add NOT NULL column `" ~ column_name ~ "` without a DEFAULT expression.") }}
  {% endif %}

  {%- if column_config.get("quote", false) -%}
    {{ adapter.quote(column_name) }}
  {%- else -%}
    {{ column_name }}
  {%- endif -%}
  {{ " " ~ data_type }}
  {%- if default_expr is not none %} default {{ default_expr }}{% endif -%}
  {%- if not_null %} not null{% endif -%}
{%- endmacro %}

{% macro risingwave__table_with_connector_missing_additive_columns(target_relation, additive_columns) %}
  {% set existing_column_names = [] %}
  {% for existing_column in adapter.get_columns_in_relation(target_relation) %}
    {% do existing_column_names.append(existing_column.name | lower) %}
  {% endfor %}

  {% set missing_columns = [] %}
  {% for column_config in additive_columns %}
    {% if column_config is not mapping %}
      {{ exceptions.raise_compiler_error("Each `additive_schema_evolution` entry must be a dictionary with `name` and `data_type`.") }}
    {% endif %}

    {% set column_name = column_config.get("name", none) %}
    {% if column_name is none or column_name | trim == "" %}
      {{ exceptions.raise_compiler_error("Each `additive_schema_evolution` entry must include a non-empty `name`.") }}
    {% endif %}

    {% if column_name | lower not in existing_column_names %}
      {% do missing_columns.append(column_config) %}
    {% endif %}
  {% endfor %}

  {{ return(missing_columns) }}
{% endmacro %}

{% macro risingwave__handle_table_with_connector_on_schema_change(target_relation) %}
  {% set on_schema_change = risingwave__validate_table_with_connector_on_schema_change(config.get("on_schema_change", "ignore")) %}

  {% if on_schema_change == "ignore" %}
    {{ return(false) }}
  {% endif %}

  {% set additive_columns = risingwave__get_table_with_connector_additive_columns() %}

  {% if additive_columns | length == 0 %}
    {% if on_schema_change == "append_new_columns" %}
      {{ exceptions.warn("`table_with_connector` cannot infer new columns from raw CREATE TABLE SQL. Configure `additive_schema_evolution` to enable additive schema evolution.") }}
    {% endif %}
    {{ return(false) }}
  {% endif %}

  {% set missing_columns = risingwave__table_with_connector_missing_additive_columns(target_relation, additive_columns) %}

  {% if missing_columns | length == 0 %}
    {{ return(false) }}
  {% elif on_schema_change == "fail" %}
    {% set missing_column_names = missing_columns | map(attribute="name") | join(", ") %}
    {{ exceptions.raise_compiler_error("`table_with_connector` schema changes detected for " ~ target_relation ~ ": missing columns [" ~ missing_column_names ~ "]. Set `on_schema_change='append_new_columns'` to apply additive changes.") }}
  {% elif on_schema_change == "append_new_columns" %}
    {% call statement('table_with_connector_add_columns') -%}
      {% for column_config in missing_columns %}
        alter table {{ target_relation }} add column {{ risingwave__render_table_with_connector_add_column(column_config) }};
      {% endfor %}
    {%- endcall %}
    {{ return(true) }}
  {% endif %}
{% endmacro %}

{% macro risingwave__truncate_relation(relation) -%}
  {% call statement('truncate_relation') -%}
    delete from {{ relation }}
  {%- endcall %}
{% endmacro %}

{%- macro risingwave__create_materialized_view_with_temp_name(temp_relation, sql) -%}
    {{ risingwave__render_sql_header() }}

  create materialized view {{ temp_relation }}
    {% set contract_config = config.get('contract') %}
    {% if contract_config.enforced %}
      {{ get_assert_columns_equivalent(sql) }}
    {%- endif %}
    {{ risingwave__render_materialized_view_options() }}
  as {{ sql }}
  ;
{%- endmacro %}

{%- macro risingwave__create_view_with_temp_name(temp_relation, sql) -%}
    {{ risingwave__render_sql_header() }}

  create view {{ temp_relation }}
    {% set contract_config = config.get('contract') %}
    {% if contract_config.enforced %}
      {{ get_assert_columns_equivalent(sql) }}
    {%- endif %}
  as {{ sql }}
  ;
{%- endmacro %}

{%- macro risingwave__swap_views(old_relation, new_relation) -%}
  alter view {{ old_relation }} swap with {{ new_relation }}
{%- endmacro %}

{%- macro risingwave__swap_materialized_views(old_relation, new_relation) -%}
  alter materialized view {{ old_relation }} swap with {{ new_relation }}
{%- endmacro %}

{#-
  A zero-downtime rebuild cuts over from the existing relation to a newly built temp
  relation. It supports existing views and materialized views only; check this before
  building the temp relation so an unsupported cut-over leaves nothing behind.
-#}
{%- macro risingwave__check_zero_downtime_relation(old_relation, target_relation) -%}
  {%- if old_relation.type not in ['view', 'materialized_view', 'materializedview'] -%}
    {{ exceptions.raise_compiler_error(
      "Cannot rebuild " ~ target_relation ~ " with zero downtime: it exists as a "
      ~ old_relation.type | replace('_', ' ')
      ~ ", and zero-downtime rebuilds can only replace a view or a materialized view."
      ~ " Run it without --vars 'zero_downtime: true', or with --full-refresh."
    ) }}
  {%- endif -%}
{%- endmacro %}

{#-
  Cuts over to the new relation and returns the old relation under its temp name. Relations
  of the same type are swapped atomically. RisingWave cannot swap a view with a materialized
  view, so when the model switched between the two, the old relation is renamed out of the
  way and the new one is renamed into place. The canonical name is missing only between
  those two statements. Objects that depend on the old relation stay attached to it, as
  they do after a swap.
-#}
{%- macro risingwave__zero_downtime_cut_over(old_relation, temp_relation, target_relation) -%}
  {%- set old_type = 'materialized_view' if old_relation.type == 'materializedview' else old_relation.type -%}
  {%- set new_type = 'materialized_view' if temp_relation.type == 'materializedview' else temp_relation.type -%}

  {%- if old_type == new_type -%}
    {% call statement('swap') -%}
      {%- if new_type == 'view' -%}
        {{ risingwave__swap_views(old_relation, temp_relation) }}
      {%- else -%}
        {{ risingwave__swap_materialized_views(old_relation, temp_relation) }}
      {%- endif -%}
    {%- endcall %}
    {{ return(temp_relation) }}
  {%- endif -%}

  {%- set retired_relation = api.Relation.create(
      identifier=temp_relation.identifier ~ '_old',
      schema=temp_relation.schema,
      database=temp_relation.database,
      type=old_type
  ) -%}
  {{ log("Replacing " ~ old_type | replace('_', ' ') ~ " " ~ old_relation ~ " with a " ~ new_type | replace('_', ' ') ~ " by renaming, because the model's materialization changed.", info=True) }}
  {% call statement('retire_old_relation') -%}
    alter {{ old_type | replace('_', ' ') }} {{ old_relation }} rename to "{{ retired_relation.identifier }}"
  {%- endcall %}
  {% call statement('promote_new_relation') -%}
    alter {{ new_type | replace('_', ' ') }} {{ temp_relation }} rename to "{{ target_relation.identifier }}"
  {%- endcall %}
  {{ return(retired_relation) }}
{%- endmacro %}

{%- macro risingwave__relation_has_dependents(relation) -%}
  {%- set relation_schema = relation.schema | replace("'", "''") -%}
  {%- set relation_identifier = relation.identifier | replace("'", "''") -%}

  {% call statement('zero_downtime_relation_has_dependents', fetch_result=True) -%}
    select exists (
      select 1
      from rw_catalog.rw_depend
      join rw_catalog.rw_relations referenced_relation
        on rw_depend.refobjid = referenced_relation.id
      join rw_catalog.rw_schemas
        on referenced_relation.schema_id = rw_schemas.id
      left join rw_catalog.rw_relations dependent_relation
        on rw_depend.objid = dependent_relation.id
      where rw_schemas.name = '{{ relation_schema }}'
        and referenced_relation.name = '{{ relation_identifier }}'
        -- Indexes are owned by their parent relation and are dropped with it.
        and (
          dependent_relation.relation_type is null
          or dependent_relation.relation_type != 'index'
        )
    ) as has_dependents
  {%- endcall %}

  {%- set result_table = load_result('zero_downtime_relation_has_dependents').table -%}
  {%- if result_table is none or result_table.rows | length == 0 -%}
    {{ return(false) }}
  {%- endif -%}

  {{ return(result_table.rows[0][0]) }}
{%- endmacro %}

{%- macro risingwave__drop_zero_downtime_temp_relation(relation) -%}
  {%- if risingwave__relation_has_dependents(relation) -%}
    {{- log("Preserving zero-downtime temporary relation because dependent objects still reference it: " ~ relation) -}}
    {{ return(false) }}
  {%- endif -%}

  {% call statement('drop_zero_downtime_temp_relation') -%}
    {% if relation.type == 'view' %}
      drop view if exists {{ relation }}
    {% elif relation.type == 'materializedview' or relation.type == 'materialized_view' %}
      drop materialized view if exists {{ relation }}
    {% else %}
      {{ exceptions.raise_compiler_error("Unsupported zero-downtime temporary relation type: " ~ relation.type) }}
    {% endif %}
  {%- endcall %}

  {{ return(true) }}
{%- endmacro %}





{#-- Unified API for managing all temporary zero downtime objects --#}

{%- macro risingwave__list_temp_objects(schema_name=none, object_types=none) -%}
  {%- if schema_name -%}
    {%- set schema_filter = "AND rw_schemas.name = '" ~ schema_name ~ "'" -%}
  {%- else -%}
    {%- set schema_filter = "" -%}
  {%- endif -%}

  {# Default to all supported object types if none specified #}
  {%- if object_types is none -%}
    {%- set object_types = ['materialized view', 'view'] -%}
  {%- endif -%}

  {# Build the type filter #}
  {%- set type_conditions = [] -%}
  {%- for obj_type in object_types -%}
    {%- do type_conditions.append("'" ~ obj_type ~ "'") -%}
  {%- endfor -%}
  {%- set type_filter = "AND relation_type IN (" ~ type_conditions | join(', ') ~ ")" -%}

  {% call statement('list_temp_objects', fetch_result=True) -%}
    SELECT
      rw_schemas.name as schema_name,
      rw_relations.name as object_name,
      rw_relations.id as object_id,
      relation_type as object_type
    FROM rw_relations
    JOIN rw_schemas ON schema_id = rw_schemas.id
    WHERE rw_schemas.name NOT IN ('rw_catalog', 'information_schema', 'pg_catalog')
      {{ type_filter }}
      AND rw_relations.name LIKE '%_dbt_zero_down_tmp_%'
      {{ schema_filter }}
    ORDER BY rw_schemas.name, relation_type, rw_relations.name
  {%- endcall %}

  {{ return(load_result('list_temp_objects').table) }}
{%- endmacro %}

{%- macro risingwave__cleanup_temp_objects(schema_name=none, object_types=none, older_than_hours=24, dry_run=true) -%}
  {%- set temp_objects = risingwave__list_temp_objects(schema_name, object_types) -%}
  {%- set obj_type_mapping = {
      'materialized view': 'materialized_view',
      'view': 'view',
      'sink': 'sink'
  } -%}

  {% if not temp_objects %}
    {{ print("No temporary objects found") }}
  {% elif dry_run %}
    {%- set object_label = "temporary object" if temp_objects | length == 1 else "temporary objects" -%}
    {{ print("Found " ~ temp_objects | length ~ " " ~ object_label) }}

    {% for temp_obj in temp_objects %}
      {%- set dbt_type = obj_type_mapping.get(temp_obj[3], temp_obj[3]) -%}

      {%- set obj_relation = api.Relation.create(
          identifier=temp_obj[1],
          schema=temp_obj[0],
          database=database,
          type=dbt_type
      ) -%}

      {% if risingwave__relation_has_dependents(obj_relation) %}
        {{ print("DRY RUN: Would preserve " ~ temp_obj[3] ~ " " ~ obj_relation ~ " because dependent objects still reference it") }}
      {% else %}
        {{ print("DRY RUN: Would drop " ~ temp_obj[3] ~ " " ~ obj_relation) }}
      {% endif %}
    {% endfor %}
  {% else %}
    {%- set object_label = "temporary object" if temp_objects | length == 1 else "temporary objects" -%}
    {{ print("Found " ~ temp_objects | length ~ " " ~ object_label) }}
    {%- set cleanup_state = namespace(active=true, dropped=0) -%}

    {# Each successful pass drops at least one object, so the initial object count
       is a safe upper bound on the number of passes needed to reach a fixed point. #}
    {% for cleanup_pass in range(1, (temp_objects | length) + 1) %}
      {% if cleanup_state.active %}
        {%- set pass_objects = risingwave__list_temp_objects(schema_name, object_types) -%}
        {%- set pass_state = namespace(dropped=0) -%}

        {% for temp_obj in pass_objects %}
          {%- set dbt_type = obj_type_mapping.get(temp_obj[3], temp_obj[3]) -%}
          {%- set obj_relation = api.Relation.create(
              identifier=temp_obj[1],
              schema=temp_obj[0],
              database=database,
              type=dbt_type
          ) -%}

          {%- set dropped = false -%}
          {% if temp_obj[3] == 'materialized view' or temp_obj[3] == 'view' %}
            {%- set dropped = risingwave__drop_zero_downtime_temp_relation(obj_relation) -%}
          {% elif temp_obj[3] == 'sink' %}
            {{ print("Dropping temporary " ~ temp_obj[3] ~ ": " ~ obj_relation) }}
            {% call statement('drop_temp_obj_' ~ cleanup_pass ~ '_' ~ loop.index) -%}
              DROP SINK IF EXISTS {{ obj_relation }}
            {%- endcall %}
            {%- set dropped = true -%}
          {% endif %}

          {% if dropped %}
            {%- set pass_state.dropped = pass_state.dropped + 1 -%}
          {% endif %}
        {% endfor %}

        {%- set cleanup_state.dropped = cleanup_state.dropped + pass_state.dropped -%}
        {% if pass_state.dropped == 0 %}
          {%- set cleanup_state.active = false -%}
        {% else %}
          {%- set dropped_label = "temporary object" if pass_state.dropped == 1 else "temporary objects" -%}
          {{ print("Cleanup pass " ~ cleanup_pass ~ " dropped " ~ pass_state.dropped ~ " " ~ dropped_label) }}
        {% endif %}
      {% endif %}
    {% endfor %}

    {%- set remaining_objects = risingwave__list_temp_objects(schema_name, object_types) -%}
    {% if remaining_objects %}
      {%- set remaining_label = "temporary object" if remaining_objects | length == 1 else "temporary objects" -%}
      {%- set remaining_pronoun = "it" if remaining_objects | length == 1 else "them" -%}
      {{ print("Preserved " ~ remaining_objects | length ~ " " ~ remaining_label ~ " because dependent objects still reference " ~ remaining_pronoun ~ ":") }}
      {% for temp_obj in remaining_objects %}
        {{ print("  - " ~ temp_obj[3] ~ " " ~ temp_obj[0] ~ "." ~ temp_obj[1]) }}
      {% endfor %}
    {% else %}
      {{ print("All temporary objects were cleaned up") }}
    {% endif %}

    {{ print("Finished cleaning up temporary objects; dropped " ~ cleanup_state.dropped) }}
  {% endif %}
{%- endmacro %}

{#-- User-friendly unified wrapper macros --#}

{%- macro list_temp_objects(schema_name=none, object_types=none) -%}
  {{ print("=== Listing Temporary Zero Downtime Objects ===") }}
  {%- if schema_name -%}
    {{ print("Schema: " ~ schema_name) }}
  {%- else -%}
    {{ print("Schema: All schemas") }}
  {%- endif -%}

  {%- if object_types -%}
    {{ print("Object Types: " ~ (object_types | join(', '))) }}
  {%- else -%}
    {{ print("Object Types: All supported types (materialized views, views)") }}
  {%- endif -%}
  {{ print("") }}

  {%- set temp_objects = risingwave__list_temp_objects(schema_name, object_types) -%}

  {% if temp_objects %}
    {{ print("Found " ~ temp_objects | length ~ " temporary objects:") }}

    {# Group by object type for better readability #}
    {%- set objects_by_type = {} -%}
    {% for temp_obj in temp_objects %}
      {%- set obj_type = temp_obj[3] -%}
      {%- if obj_type not in objects_by_type -%}
        {%- do objects_by_type.update({obj_type: []}) -%}
      {%- endif -%}
      {%- do objects_by_type[obj_type].append(temp_obj) -%}
    {% endfor %}

    {% for obj_type, objects in objects_by_type.items() %}
      {{ print("") }}
      {{ print(obj_type | title ~ "s (" ~ objects | length ~ "):") }}
      {% for obj in objects %}
        {{ print("  - " ~ obj[0] ~ "." ~ obj[1]) }}
      {% endfor %}
    {% endfor %}
  {% else %}
    {{ print("No temporary objects found.") }}
  {% endif %}
  {{ print("") }}
{%- endmacro %}

{%- macro cleanup_temp_objects(schema_name=none, object_types=none, dry=false) -%}
  {{ print("=== Temporary Zero Downtime Objects Cleanup ===") }}
  {%- if schema_name -%}
    {{ print("Schema: " ~ schema_name) }}
  {%- else -%}
    {{ print("Schema: All schemas") }}
  {%- endif -%}

  {%- if object_types -%}
    {{ print("Object Types: " ~ (object_types | join(', '))) }}
  {%- else -%}
    {{ print("Object Types: All supported types") }}
  {%- endif -%}
  {{ print("Mode: " ~ ("DRY RUN" if dry else "EXECUTE")) }}
  {{ print("") }}

  {{ risingwave__cleanup_temp_objects(schema_name=schema_name, object_types=object_types, dry_run=dry) }}

  {% if dry %}
    {{ print("") }}
    {{ print("To actually clean up these temporary objects, run:") }}
    {% if schema_name and object_types %}
      {{ print('dbt run-operation cleanup_temp_objects --args \'{"schema_name": "' ~ schema_name ~ '", "object_types": ["' ~ (object_types | join('", "')) ~ '"]}\'') }}
    {% elif schema_name %}
      {{ print('dbt run-operation cleanup_temp_objects --args \'{"schema_name": "' ~ schema_name ~ '"}\'') }}
    {% elif object_types %}
      {{ print('dbt run-operation cleanup_temp_objects --args \'{"object_types": ["' ~ (object_types | join('", "')) ~ '"]}\'') }}
    {% else %}
      {{ print('dbt run-operation cleanup_temp_objects') }}
    {% endif %}
  {% endif %}
{%- endmacro %}
