-- Intermediate: unified billing. This is the model that reconciles the two very
-- different billing systems onto a single canonical grain:
--
--     one row per customer, per source system, per calendar month, with the
--     recurring revenue (MRR) active in that month, in USD.
--
-- Zuora (subscription model): each charge version is "exploded" across the
-- months its effective window covers, then summed per account-month.
-- Stripe (transaction model): succeeded subscription charges are summed per
-- customer-month directly, the transactions already happen monthly.
--
-- Only positive recurring revenue is emitted here; a customer-month with no
-- recurring revenue simply does not appear (the NRR mart fills those gaps so it
-- can detect churn). New-business vs retention is NOT decided here, that is the
-- mart's job. This layer only answers "how much MRR did each customer have each
-- month?".

with month_spine as (

    select cast(date_month as date) as billing_month
    from (
        {{ dbt_utils.date_spine(
            datepart="month",
            start_date="'" ~ var('nrr_spine_start') ~ "'",
            end_date="'" ~ var('nrr_spine_end') ~ "'"
        ) }}
    ) as spine

),

-- ---------------------------------------------------------------------------
-- Zuora: explode each active recurring charge across the months it covers
-- ---------------------------------------------------------------------------
zuora_charges as (

    select * from {{ ref('stg_zuora') }}
    where is_recurring_revenue

),

zuora_monthly as (

    select
        'zuora' as source_system,
        zuora_charges.customer_id,
        zuora_charges.customer_name,
        month_spine.billing_month,
        sum(zuora_charges.mrr) as mrr
    from zuora_charges
    inner join month_spine
        on month_spine.billing_month >= date_trunc('month', zuora_charges.effective_start_date)
        and (
            zuora_charges.effective_end_date is null
            or month_spine.billing_month < date_trunc('month', zuora_charges.effective_end_date)
        )
    group by 1, 2, 3, 4

),

-- ---------------------------------------------------------------------------
-- Stripe: keep only the recurring invoice line items (plans + add-ons), then sum
-- them per customer per month into one MRR figure, collapsing the several lines
-- a customer may have in a month down to Zuora's grain. One-off lines (setup fees,
-- overages) and failed payments were excluded upstream by is_recurring_revenue.
-- ---------------------------------------------------------------------------
stripe_lines as (

    select * from {{ ref('stg_stripe') }}
    where is_recurring_revenue

),

stripe_monthly as (

    select
        'stripe' as source_system,
        customer_id,
        max(customer_email) as customer_name,
        billing_month,
        sum(net_amount_usd) as mrr
    from stripe_lines
    group by 1, 2, 4

),

-- ---------------------------------------------------------------------------
-- Union the two sources onto the shared grain
-- ---------------------------------------------------------------------------
unified as (

    select * from zuora_monthly
    union all
    select * from stripe_monthly

),

final as (

    select
        -- surrogate key for the customer, namespaced by source so the disjoint
        -- Zuora and Stripe id spaces never collide
        {{ dbt_utils.generate_surrogate_key(['source_system', 'customer_id']) }} as customer_key,
        source_system,
        customer_id,
        customer_name,
        billing_month,
        round(mrr, 2) as mrr
    from unified
    -- a refunded-to-zero Stripe month nets to 0 and is not active revenue
    where mrr > 0

)

select * from final
