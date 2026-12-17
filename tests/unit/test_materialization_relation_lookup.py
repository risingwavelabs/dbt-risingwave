import importlib.util
import re
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest
from dbt.adapters.risingwave.relation import RisingWaveRelation
from dbt.clients.jinja import get_rendered
from dbt_common.clients.jinja import CallableMacroGenerator, MacroReturn


MATERIALIZATION_DIR = (
    Path(__file__).resolve().parents[2]
    / "dbt"
    / "include"
    / "risingwave"
    / "macros"
    / "materializations"
)
ADAPTER_MACROS = MATERIALIZATION_DIR.parent / "adapters.sql"
INCREMENTAL_STRATEGY_MACROS = MATERIALIZATION_DIR / "incremental_strategies.sql"
VALIDATION_MACROS = MATERIALIZATION_DIR.parent / "validation.sql"
CONNECTIONS = MATERIALIZATION_DIR.parents[3] / "adapters" / "risingwave" / "connections.py"

NATIVE_MODEL_SESSION_SETTINGS = {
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
}


def test_connector_materializations_use_catalog_relation_lookup():
    for filename in ("table_with_connector.sql", "sink.sql", "source.sql", "subscription.sql"):
        materialization = (MATERIALIZATION_DIR / filename).read_text()

        assert "risingwave__get_relation_without_caching(target_relation)" in materialization
        assert "adapter.get_relation" not in materialization


def test_connector_materializations_apply_grants():
    for filename in ("table_with_connector.sql", "sink.sql", "source.sql", "subscription.sql"):
        materialization = (MATERIALIZATION_DIR / filename).read_text()

        assert 'config.get("grants")' in materialization
        assert "should_revoke(existing_relation=old_relation" in materialization
        assert "apply_grants(target_relation, grant_config" in materialization


def test_secret_materialization_uses_secret_catalog_lifecycle():
    materialization = (MATERIALIZATION_DIR / "secret.sql").read_text()

    assert "type='secret'" in materialization
    assert "rw_catalog.rw_secrets" in materialization
    assert "rw_catalog.rw_schemas" in materialization
    assert "drop secret if exists {{ target_relation }} cascade" in materialization
    assert "risingwave__run_sql(sql)" in materialization
    assert 'config.get("grants")' in materialization
    assert "apply_grants(target_relation, grant_config" in materialization
    assert "adapter.get_relation" not in materialization


def test_secret_grants_use_secret_catalog_and_usage_privilege():
    grants = (MATERIALIZATION_DIR / "grants.sql").read_text()
    adapter_macros = ADAPTER_MACROS.read_text()

    assert "relation.type == 'secret'" in grants
    assert "rw_catalog.rw_secrets" in grants
    assert "then 'usage'" in grants
    assert "relation.type == 'secret' %} secret" in grants
    assert "drop secret if exists {{ relation }} cascade" in adapter_macros


def test_subscription_materialization_stays_in_current_database():
    materialization = (MATERIALIZATION_DIR / "subscription.sql").read_text()
    adapter_macros = ADAPTER_MACROS.read_text()

    assert "set database" not in materialization.lower()
    assert "set database" not in adapter_macros.lower()
    assert "risingwave__create_subscription(target_relation, sql)" in materialization
    assert "sql | trim" in adapter_macros
    assert 'config.get("subscription_source"' not in adapter_macros
    assert 'config.get("relation"' not in adapter_macros
    assert 'config.get("from"' not in adapter_macros
    assert 'config.get("from_name"' not in adapter_macros
    assert 'config.get("from_schema"' not in adapter_macros


def test_native_session_model_configs_are_allowlisted():
    adapter_macros = ADAPTER_MACROS.read_text()

    for setting in NATIVE_MODEL_SESSION_SETTINGS:
        assert f'"{setting}"' in adapter_macros

    assert 'config.get("background_ddl", none)' in adapter_macros
    assert "risingwave__native_model_session_settings()" in adapter_macros
    assert "set database" not in adapter_macros.lower()


def test_adapter_validation_rules_are_documented_in_macro():
    validation_macros = VALIDATION_MACROS.read_text()

    assert "risingwave_adapter_validation" in validation_macros
    assert "`retention_seconds` is not a supported option on `CREATE MATERIALIZED VIEW`" in validation_macros
    assert "`CREATE SUBSCRIPTION` uses `WITH (retention = ...)`" in validation_macros
    assert "`indexes[].unique` is a PostgreSQL adapter option" in validation_macros
    assert "`indexes[].type` is a PostgreSQL adapter option" in validation_macros
    assert "`zero_downtime` is only supported" in validation_macros
    assert (
        "`backfill_order` is only used by materialized-view materializations" in validation_macros
    )
    assert "RW001" in validation_macros
    assert "RW009" in validation_macros
    assert "RW010" in validation_macros
    assert (
        "`materialized_view_options` is only used by materialized-view materializations"
        in validation_macros
    )
    assert "RW011" in validation_macros


def test_backfill_order_renders_fixed_materialized_view_option():
    rendered = render_adapter_macro(
        "risingwave__render_materialized_view_options",
        {
            "backfill_order": [
                " public.dim -> public.fact ",
                '"Sales Schema"."History" -> "Sales Schema"."Events"',
            ]
        },
    )

    assert rendered == (
        "with (backfill_order = FIXED("
        "public.dim -> public.fact, "
        '"Sales Schema"."History" -> "Sales Schema"."Events"))'
    )


def test_unset_backfill_order_does_not_render_materialized_view_options():
    assert (
        render_adapter_macro(
            "risingwave__render_materialized_view_options",
            {},
        )
        == ""
    )


@pytest.mark.parametrize(
    "backfill_order",
    [
        [],
        "public.dim -> public.fact",
        {"dim": "fact"},
        ["public.dim -> public.fact", 42],
        ["public.dim -> public.fact", "  "],
        ["{{ '' }}"],
    ],
)
def test_backfill_order_rejects_invalid_config(backfill_order):
    with pytest.raises(ValueError, match="backfill_order"):
        render_adapter_macro(
            "risingwave__render_materialized_view_options",
            {"backfill_order": backfill_order},
        )


def test_backfill_order_renders_templated_edges():
    relations = {"dim": '"dev"."staging"."dim"', "fact": '"dev"."public"."fact"'}

    rendered = render_adapter_macro(
        "risingwave__render_materialized_view_options",
        {
            "backfill_order": [
                "{{ ref('dim') }} -> {{ ref('fact') }}",
                "public.other -> {{ ref('fact') }}",
            ]
        },
        extra_context={"ref": relations.get},
    )

    assert rendered == (
        "with (backfill_order = FIXED("
        '"dev"."staging"."dim" -> "dev"."public"."fact", '
        'public.other -> "dev"."public"."fact"))'
    )


def test_materialized_view_options_render_with_clause():
    rendered = render_adapter_macro(
        "risingwave__render_materialized_view_options",
        {
            "materialized_view_options": {
                "backfill_rate_limit": 1000,
                "cloud.serverless_backfill_enabled": True,
                "resource_group": "rg's",
            }
        },
    )

    assert rendered == (
        "with (backfill_rate_limit = 1000, "
        "cloud.serverless_backfill_enabled = true, "
        "resource_group = 'rg''s')"
    )


def test_materialized_view_options_share_with_clause_with_backfill_order():
    rendered = render_adapter_macro(
        "risingwave__render_materialized_view_options",
        {
            "backfill_order": ["public.dim -> public.fact"],
            "materialized_view_options": {"backfill_rate_limit": 0},
        },
    )

    assert rendered == (
        "with (backfill_order = FIXED(public.dim -> public.fact), backfill_rate_limit = 0)"
    )


@pytest.mark.parametrize("materialized_view_options", [None, {}])
def test_unset_or_empty_materialized_view_options_render_nothing(materialized_view_options):
    assert (
        render_adapter_macro(
            "risingwave__render_materialized_view_options",
            {"materialized_view_options": materialized_view_options},
        )
        == ""
    )


@pytest.mark.parametrize(
    "materialized_view_options",
    [
        "backfill_rate_limit = 1000",
        ["backfill_rate_limit", 1000],
        {"backfill_rate_limit = 1) as select 1; --": 1000},
        {"": 1000},
        {1: 1000},
        {"backfill_rate_limit": None},
        {"backfill_rate_limit": [1000]},
        {"backfill_rate_limit": {"value": 1000}},
        {"backfill_order": "FIXED(public.dim -> public.fact)"},
        {"BACKFILL_ORDER": "FIXED(public.dim -> public.fact)"},
    ],
)
def test_materialized_view_options_reject_invalid_config(materialized_view_options):
    with pytest.raises(ValueError, match="materialized_view_options"):
        render_adapter_macro(
            "risingwave__render_materialized_view_options",
            {"materialized_view_options": materialized_view_options},
        )


def test_materialized_view_options_do_not_reach_index_ddl():
    rendered = render_adapter_macro(
        "risingwave__get_create_index_sql",
        {"materialized_view_options": {"backfill_rate_limit": 1000}},
        RisingWaveRelation.create(database="dev", schema="public", identifier="events_mv"),
        {"columns": ["user_id"]},
        extra_context={
            "adapter": SimpleNamespace(
                parse_index=lambda index: SimpleNamespace(columns=index["columns"])
            ),
            "risingwave__render_sql_header": lambda: "",
            "risingwave__get_index_name": lambda name, columns: "idx",
        },
    )

    assert "create index if not exists" in rendered
    assert "backfill_rate_limit" not in rendered


def test_backfill_order_is_rendered_for_normal_and_zero_downtime_mv_creation():
    adapter_macros = ADAPTER_MACROS.read_text()

    for macro_name in (
        "risingwave__create_materialized_view_as",
        "risingwave__create_materialized_view_with_temp_name",
    ):
        macro_start = adapter_macros.index(f"macro {macro_name}")
        macro_end = adapter_macros.index("endmacro", macro_start)
        macro = adapter_macros[macro_start:macro_end]

        assert macro.count("risingwave__render_materialized_view_options()") == 1
        assert macro.index("risingwave__render_materialized_view_options()") < macro.index(
            "as {{ sql }}"
        )


def test_adapter_validation_is_wired_into_materializations():
    expected_calls = {
        "materialized_view.sql": "risingwave__validate_model_sql(sql, 'materialized_view', true)",
        "materializedview.sql": "risingwave__validate_model_sql(sql, 'materializedview', true)",
        "table.sql": "risingwave__validate_model_sql(sql, 'table', true)",
        "view.sql": "risingwave__validate_model_sql(sql, 'view', true)",
        "incremental.sql": "risingwave__validate_model_sql(sql, 'incremental', true)",
        "subscription.sql": 'risingwave__validate_model_sql(sql, "subscription", true)',
        "source.sql": 'risingwave__validate_model_sql(sql, "source", false)',
        "table_with_connector.sql": 'risingwave__validate_model_sql(sql, "table_with_connector", false)',
        "connection.sql": "risingwave__validate_model_sql(sql, 'connection', false)",
        "secret.sql": "risingwave__validate_model_sql(sql, 'secret', false)",
    }

    for filename, expected_call in expected_calls.items():
        materialization = (MATERIALIZATION_DIR / filename).read_text()
        assert expected_call in materialization

    sink = (MATERIALIZATION_DIR / "sink.sql").read_text()
    assert 'config.get("connector")' in sink
    assert 'risingwave__validate_model_sql(sql, "sink", connector is not none)' in sink


def test_zero_downtime_immediate_cleanup_is_dependency_safe():
    materialized_view = (MATERIALIZATION_DIR / "materialized_view.sql").read_text()
    view = (MATERIALIZATION_DIR / "view.sql").read_text()
    adapter_macros = ADAPTER_MACROS.read_text()

    for materialization in (materialized_view, view):
        assert "risingwave__drop_zero_downtime_temp_relation(retired_relation)" in materialization
        assert "risingwave__drop_relation(temp_relation)" not in materialization

    assert "rw_catalog.rw_depend" in adapter_macros
    assert (
        "Preserving zero-downtime temporary relation because dependent objects still reference it"
        in adapter_macros
    )
    assert "drop materialized view if exists {{ relation }}" in adapter_macros
    assert "drop view if exists {{ relation }}" in adapter_macros
    assert "DROP MATERIALIZED VIEW IF EXISTS {{ obj_relation }} CASCADE" not in adapter_macros
    assert "DROP VIEW IF EXISTS {{ obj_relation }} CASCADE" not in adapter_macros


def test_cleanup_temp_objects_retries_until_fixed_point():
    adapter_macros = ADAPTER_MACROS.read_text()
    macro_start = adapter_macros.index(
        "{%- macro risingwave__cleanup_temp_objects"
    )
    macro_end = adapter_macros.index("{%- endmacro %}", macro_start)
    cleanup_macro = adapter_macros[macro_start:macro_end]

    assert cleanup_macro.count(
        "risingwave__list_temp_objects(schema_name, object_types)"
    ) == 3
    assert "namespace(active=true, dropped=0)" in cleanup_macro
    assert "for cleanup_pass in range(1, (temp_objects | length) + 1)" in cleanup_macro
    assert "pass_state.dropped == 0" in cleanup_macro
    assert "Preserved " in cleanup_macro


def test_zero_downtime_materialized_view_prebuilds_and_promotes_indexes():
    materialized_view = (MATERIALIZATION_DIR / "materialized_view.sql").read_text()
    adapter_macros = ADAPTER_MACROS.read_text()

    create_temp = "risingwave__create_materialized_view_with_temp_name(temp_relation, sql)"
    build_indexes = "create_indexes(temp_relation)"
    swap = "risingwave__zero_downtime_cut_over(old_relation, temp_relation, target_relation)"
    handoff = "risingwave__handoff_zero_downtime_indexes(temp_relation, target_relation)"
    cleanup = "risingwave__drop_zero_downtime_temp_relation(retired_relation)"

    assert materialized_view.index(create_temp) < materialized_view.index(build_indexes)
    assert materialized_view.index(build_indexes) < materialized_view.index(swap)
    assert materialized_view.index(swap) < materialized_view.index(handoff)
    assert materialized_view.index(handoff) < materialized_view.index(cleanup)
    assert (
        "create_indexes(target_relation)"
        not in materialized_view[materialized_view.index(handoff) :]
    )

    assert "macro risingwave__get_rename_index_sql" in adapter_macros
    assert "macro risingwave__handoff_zero_downtime_indexes" in adapter_macros
    assert "retire_zero_downtime_index_" in adapter_macros
    assert "promote_zero_downtime_index_" in adapter_macros
    assert "dependent_relation.relation_type != 'index'" in adapter_macros


def test_sink_zero_downtime_uses_replace_sink_for_from_relation():
    sink = (MATERIALIZATION_DIR / "sink.sql").read_text()
    adapter_macros = ADAPTER_MACROS.read_text()
    validation_macros = VALIDATION_MACROS.read_text()

    assert 'config.get("zero_downtime", {})' in sink
    assert 'var("zero_downtime", false)' in sink
    assert "old_relation is not none and not full_refresh_mode and zero_downtime_mode" in sink
    assert "risingwave__replace_sink(target_relation, replace_from_relation)" in sink
    assert "risingwave__wait_for_replace_sink(target_relation)" in sink
    assert "full_refresh_mode=relation_recreated" in sink
    assert "replace sink {{ relation }}" in adapter_macros
    assert "macro risingwave__wait_for_replace_sink(relation)" in adapter_macros
    assert "forces replacement sinks to background creation" in adapter_macros
    assert "replace sink if not exists" not in adapter_macros
    assert "RisingWave REPLACE SINK does not support AS query yet" in adapter_macros
    assert "Raw sink DDL cannot be safely rewritten" in adapter_macros
    assert "['materialized_view', 'view', 'sink']" in validation_macros


@pytest.mark.parametrize(
    ("sql", "is_query"),
    [
        ('"dev"."public"."selected_orders"', False),
        ('"dev"."preselect"."orders"', False),
        ("\n  \"dev\".\"public\".\"orders\"\n", False),
        ("select id from orders", True),
        ("  SELECT id from orders", True),
        ("with x as (select 1) select * from x", True),
        ("-- leading comment\n/* block\ncomment */ select 1", True),
        ("(select 1)", True),
        ("values (1)", True),
    ],
)
def test_sink_ddl_detects_query_by_first_keyword(sql, is_query):
    assert (
        render_adapter_macro(
            "risingwave__sql_is_query",
            {},
            sql,
            extra_context={"modules": SimpleNamespace(re=re)},
        )
        is is_query
    )


def test_sink_ddl_uses_query_detection_instead_of_substring_match():
    adapter_macros = ADAPTER_MACROS.read_text()

    assert "{% if risingwave__sql_is_query(sql) -%}" in adapter_macros
    assert '"select" in sql.lower()' not in adapter_macros


def render_delete_insert(unique_key, incremental_predicates=None):
    return render_adapter_macro(
        "risingwave__get_delete_insert_merge_sql",
        {},
        '"dev"."public"."target"',
        '"target__dbt_tmp"',
        unique_key,
        [SimpleNamespace(name="id"), SimpleNamespace(name="batch_id")],
        incremental_predicates,
        extra_context={
            "get_quoted_csv": lambda names: ", ".join(f'"{name}"' for name in names)
        },
        macro_file=INCREMENTAL_STRATEGY_MACROS,
    )


def normalize_sql(sql):
    return " ".join(sql.split())


def test_delete_insert_does_not_alias_delete_target():
    rendered = normalize_sql(render_delete_insert("id", ["batch_id > 0"]))

    assert "DBT_INTERNAL" not in rendered
    assert (
        'delete from "dev"."public"."target" where id in '
        '( select distinct id from "target__dbt_tmp" ) and batch_id > 0 ;'
    ) in rendered
    assert (
        'insert into "dev"."public"."target" ("id", "batch_id") '
        '( select "id", "batch_id" from "target__dbt_tmp" )'
    ) in rendered


def test_delete_insert_compares_composite_keys_as_rows():
    rendered = normalize_sql(render_delete_insert(["id", "batch_id"]))

    assert (
        'where row(id, batch_id) in '
        '( select distinct row(id, batch_id) from "target__dbt_tmp" );'
    ) in rendered


def test_incremental_strategies_exclude_merge():
    from dbt.adapters.risingwave.impl import RisingWaveAdapter

    strategies = RisingWaveAdapter.valid_incremental_strategies(None)

    assert strategies == ["append", "delete+insert", "microbatch"]


def test_incremental_strategy_is_resolved_before_building_temp_relation():
    incremental = (MATERIALIZATION_DIR / "incremental.sql").read_text()

    assert incremental.index("adapter.get_incremental_strategy_macro") < incremental.index(
        "risingwave__create_table_as(False, temp_relation, sql)"
    )


def test_zero_downtime_grants_are_applied_before_swap():
    materialized_view = (MATERIALIZATION_DIR / "materialized_view.sql").read_text()
    view = (MATERIALIZATION_DIR / "view.sql").read_text()

    assert materialized_view.index("apply_grants(temp_relation") < materialized_view.index(
        "risingwave__zero_downtime_cut_over(old_relation, temp_relation, target_relation)"
    )
    assert "apply_grants(target_relation, grant_config, should_revoke=should_revoke) %}\n    {% else %}" not in materialized_view
    assert view.index("apply_grants(temp_relation") < view.index(
        "risingwave__zero_downtime_cut_over(old_relation, temp_relation, target_relation)"
    )


@pytest.mark.parametrize(
    ("relation_type", "expected_query"),
    [
        ("table", 'WAIT TABLE "analytics"."daily orders"'),
        ("materialized_view", 'WAIT MATERIALIZED VIEW "analytics"."daily orders"'),
        ("sink", 'WAIT SINK "analytics"."daily orders"'),
    ],
)
def test_background_ddl_wait_targets_only_the_created_relation(relation_type, expected_query):
    relation = RisingWaveRelation.create(
        database="dev",
        schema="analytics",
        identifier="daily orders",
        type=relation_type,
    )

    assert execute_wait_macro(
        "risingwave__wait_for_background_ddl",
        relation,
        relation_type,
        background_ddl=True,
    ) == [expected_query]


def test_background_ddl_wait_targets_generated_index_name():
    relation = RisingWaveRelation.create(
        database="dev",
        schema="analytics",
        identifier="daily orders",
        type="materialized_view",
    )

    assert execute_wait_macro(
        "risingwave__wait_for_background_ddl",
        relation,
        "index",
        "__dbt_index_daily orders_id",
        background_ddl=True,
    ) == ['WAIT INDEX "analytics"."__dbt_index_daily orders_id"']


def test_background_index_change_wait_parses_only_columns():
    relation = RisingWaveRelation.create(
        database="dev",
        schema="analytics",
        identifier="daily orders",
        type="materialized_view",
    )
    parsed_configs = []
    waits = []

    def parse_index(index_config):
        parsed_configs.append(index_config)
        if set(index_config) != {"columns"}:
            raise ValueError("unexpected index config property")
        return SimpleNamespace(columns=index_config["columns"])

    index_changes = [
        SimpleNamespace(
            action="drop",
            context=SimpleNamespace(as_node_config={"columns": ["old_id"]}),
        ),
        SimpleNamespace(
            action="create",
            context=SimpleNamespace(
                as_node_config={
                    "columns": ["event_type"],
                    "include": ["user_id"],
                    "distributed_by": ["event_type"],
                }
            ),
        ),
    ]
    macro = SimpleNamespace(
        name="risingwave__wait_for_background_index_changes",
        macro_sql=ADAPTER_MACROS.read_text(),
    )
    context = {
        "config": {"background_ddl": True},
        "return": lambda value: (_ for _ in ()).throw(MacroReturn(value)),
        "adapter": SimpleNamespace(parse_index=parse_index),
        "risingwave__background_ddl_enabled": lambda: True,
        "risingwave__get_index_name": (
            lambda identifier, columns: f"__dbt_index_{identifier}_{'_'.join(columns)}"
        ),
        "risingwave__wait_for_background_ddl": lambda *args: waits.append(args),
    }

    CallableMacroGenerator(macro, context)(relation, index_changes)

    assert parsed_configs == [{"columns": ["event_type"]}]
    assert [(args[1], args[2]) for args in waits] == [
        ("index", "__dbt_index_daily orders_event_type")
    ]


def test_background_ddl_wait_is_skipped_when_disabled():
    relation = RisingWaveRelation.create(
        database="dev",
        schema="analytics",
        identifier="events",
        type="sink",
    )

    assert (
        execute_wait_macro(
            "risingwave__wait_for_background_ddl",
            relation,
            "sink",
            background_ddl=False,
        )
        == []
    )


def test_replace_sink_wait_targets_only_the_replaced_sink():
    relation = RisingWaveRelation.create(
        database="dev",
        schema="analytics",
        identifier="events sink",
        type="sink",
    )

    assert execute_wait_macro("risingwave__wait_for_replace_sink", relation) == [
        'WAIT SINK "analytics"."events sink"'
    ]


def test_profile_session_settings_are_allowlisted():
    connections = load_local_connections_module()

    assert set(connections.RISINGWAVE_PROFILE_SESSION_SETTINGS) == NATIVE_MODEL_SESSION_SETTINGS
    assert "background_ddl" not in connections.RISINGWAVE_PROFILE_SESSION_SETTINGS


def test_profile_credentials_accept_streaming_cache_refill_policy():
    connections = load_local_connections_module()

    credentials = connections.RisingWaveCredentials.from_dict(
        {
            "host": "127.0.0.1",
            "user": "root",
            "password": "",
            "port": 4566,
            "dbname": "dev",
            "schema": "public",
            "streaming_cache_refill_policy": "both",
        }
    )

    assert credentials.streaming_cache_refill_policy == "both"


def test_streaming_cache_refill_policy_renders_in_model_sql_header():
    rendered = render_adapter_macro(
        "risingwave__render_sql_header",
        {"streaming_cache_refill_policy": "both"},
        extra_context={
            "risingwave__native_model_session_settings": lambda: ["streaming_cache_refill_policy"],
            "risingwave__render_session_config_value": lambda value: render_adapter_macro(
                "risingwave__render_session_config_value", {}, value
            ),
        },
    )

    assert rendered == "set streaming_cache_refill_policy = 'both';"


def test_profile_session_settings_render_safe_set_statements():
    connections = load_local_connections_module()

    class FakeCursor:
        def __init__(self):
            self.statements = []
            self.closed = False

        def execute(self, sql):
            self.statements.append(sql)

        def close(self):
            self.closed = True

    class FakeHandle:
        def __init__(self):
            self.cursor_obj = FakeCursor()

        def cursor(self):
            return self.cursor_obj

    handle = FakeHandle()
    credentials = SimpleNamespace(
        streaming_cache_refill_policy="both",
        streaming_parallelism_for_materialized_view="bounded(16)",
        streaming_parallelism_for_source="ratio(0.5)",
        backfill_rate_limit=1000,
        enable_serverless_backfill=True,
        enable_index_selection=False,
    )

    connections.RisingWaveConnectionManager._configure_session(handle, credentials)

    assert handle.cursor_obj.closed
    assert handle.cursor_obj.statements == [
        "SET RW_IMPLICIT_FLUSH TO true",
        "SET streaming_cache_refill_policy = 'both'",
        "SET enable_serverless_backfill = true",
        "SET backfill_rate_limit = 1000",
        "SET streaming_parallelism_for_materialized_view = 'bounded(16)'",
        "SET streaming_parallelism_for_source = 'ratio(0.5)'",
        "SET enable_index_selection = false",
    ]


def load_local_connections_module():
    module_name = "local_risingwave_connections"
    spec = importlib.util.spec_from_file_location(module_name, CONNECTIONS)
    module = importlib.util.module_from_spec(spec)
    sys.modules[module_name] = module
    spec.loader.exec_module(module)
    return module


def render_adapter_macro(name, config, *args, extra_context=None, macro_file=ADAPTER_MACROS):
    def dbt_return(value):
        raise MacroReturn(value)

    def raise_compiler_error(message):
        raise ValueError(message)

    def render(value):
        return get_rendered(value, context)

    macro = SimpleNamespace(name=name, macro_sql=macro_file.read_text())
    context = {
        "config": config,
        "exceptions": SimpleNamespace(
            raise_compiler_error=raise_compiler_error,
        ),
        "return": dbt_return,
        "render": render,
        "modules": SimpleNamespace(re=re),
    }
    context.update(extra_context or {})
    return CallableMacroGenerator(macro, context)(*args)


def execute_wait_macro(name, *args, background_ddl=None):
    queries = []

    def dbt_return(value):
        raise MacroReturn(value)

    def raise_compiler_error(message):
        raise ValueError(message)

    macro = SimpleNamespace(name=name, macro_sql=ADAPTER_MACROS.read_text())
    context = {
        "config": {"background_ddl": background_ddl},
        "exceptions": SimpleNamespace(raise_compiler_error=raise_compiler_error),
        "return": dbt_return,
        "run_query": queries.append,
        "risingwave__background_ddl_enabled": lambda: background_ddl,
    }
    CallableMacroGenerator(macro, context)(*args)
    return queries
