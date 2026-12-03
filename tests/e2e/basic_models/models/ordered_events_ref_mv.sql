{{ config(
    materialized='materialized_view',
    backfill_order=["{{ ref('backfill_dimension_custom_schema') }} -> {{ ref('base_table') }}"]
) }}

select
    events.id,
    events.payload,
    dimensions.category
from {{ ref('base_table') }} as events
join {{ ref('backfill_dimension_custom_schema') }} as dimensions using (id)
