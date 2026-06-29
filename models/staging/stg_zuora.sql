-- Staging: Zuora subscriptions. One row per rate-plan-charge version (1:1 with
-- the source). We standardise names/types and normalise every recurring charge
-- to a Monthly Recurring Revenue (MRR) figure so downstream layers never have to
-- think about billing cadence again. One-time charges (e.g. setup fees) are kept
-- but flagged non-recurring so they can be excluded from revenue retention.

with source as (

    select * from {{ source('zuora', 'zuora_subscriptions') }}

),

renamed as (

    select
        -- ids
        charge_id,
        subscription_id,
        subscription_name,
        account_id as customer_id,
        account_name as customer_name,
        customer_segment,

        -- product attributes
        product_name,
        rate_plan_name,
        charge_type,
        billing_period,
        amendment_type,
        subscription_status,
        cast(quantity as integer) as quantity,

        -- amounts
        cast(charge_amount as {{ dbt.type_numeric() }}) as charge_amount,
        currency,

        -- A charge contributes to recurring revenue whenever it is a Recurring
        -- charge. Crucially we do NOT filter on subscription_status here: a
        -- cancelled/suspended subscription still earned revenue for every month
        -- inside its effective window. The effective_start/effective_end dates
        -- (set to the cancellation/suspension date) already stop the revenue at
        -- the right month, filtering on status would wrongly erase the entire
        -- history of any customer who later churned.
        (charge_type = 'Recurring') as is_recurring_revenue,

        -- normalise the per-period amount to a monthly figure (MRR)
        case
            when charge_type != 'Recurring' then 0
            when billing_period = 'Annual' then cast(charge_amount as {{ dbt.type_numeric() }}) / 12
            when billing_period = 'Quarter' then cast(charge_amount as {{ dbt.type_numeric() }}) / 3
            else cast(charge_amount as {{ dbt.type_numeric() }})
        end as mrr,

        -- dates: effective_end_date is exclusive; null means still active
        cast(term_start_date as date) as term_start_date,
        cast(term_end_date as date) as term_end_date,
        cast(effective_start_date as date) as effective_start_date,
        cast(nullif(effective_end_date, '') as date) as effective_end_date,
        cast(created_date as timestamp) as created_at,
        cast(updated_date as timestamp) as updated_at,

        -- metadata
        cast(_synced_at as timestamp) as _loaded_at

    from source

)

select * from renamed
