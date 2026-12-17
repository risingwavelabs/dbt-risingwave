{{ config(
    materialized='materialized_view',
    materialized_view_options={'backfill_rate_limit': 1000000},
    indexes=[{'columns': ['id']}]
) }}

select
    id,
    payload
from {{ ref('base_table') }}
