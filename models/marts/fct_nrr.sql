{{ config(materialized='table') }}

-- Mart: Net Revenue Retention (NRR). One row per month per source system, plus a
-- 'combined' roll-up that unifies the acquired Stripe business with the Hudl
-- Zuora business
--
-- Method (cohort retention, see docs/nrr_definitions.md):
--   1. Build a dense customer x month grid from each customer's first active
--      month onward, so a drop to zero MRR is visible as churn.
--   2. Use lag() to put each customer's prior-period MRR beside the current one.
--   3. Classify the movement into expansion / contraction / churn / new business.
--   4. Aggregate per period. NRR measures the existing base only, so NEW business
--      is reported but excluded from the ratio.
--
--   NRR = (starting_mrr + expansion - contraction - churn) / starting_mrr
--       = ending_mrr_from_cohort / starting_mrr

with unified as (

    select * from {{ ref('int_unified_billing') }}

),

month_spine as (

    select cast(date_month as date) as billing_month
    from (
        {{ dbt_utils.date_spine(
            datepart="month",
            start_date="'" ~ var('nrr_spine_start') ~ "'",
            end_date="'" ~ var('nrr_spine_end') ~ "'"
        ) }}
    ) as spine

),

-- one record per customer, with the first month they had recurring revenue
customers as (

    select
        customer_key,
        source_system,
        min(billing_month) as first_active_month
    from unified
    group by 1, 2

),

-- dense grid: every customer x every month from their first active month on.
-- Months with no revenue resolve to 0 MRR, which is how churn becomes visible.
customer_months as (

    select
        customers.customer_key,
        customers.source_system,
        month_spine.billing_month,
        coalesce(unified.mrr, 0) as mrr
    from customers
    inner join month_spine
        on month_spine.billing_month >= customers.first_active_month
    left join unified
        on unified.customer_key = customers.customer_key
        and unified.billing_month = month_spine.billing_month

),

-- place the prior-period MRR next to the current one for each customer
with_prior as (

    select
        customer_key,
        source_system,
        billing_month,
        mrr as current_mrr,
        coalesce(
            lag(mrr, {{ var('nrr_lookback_months') }})
                over (partition by customer_key order by billing_month),
            0
        ) as prior_mrr
    from customer_months

),

-- classify each customer-month's movement vs the prior period
classified as (

    select
        billing_month,
        source_system,
        customer_key,
        prior_mrr,
        current_mrr,

        -- cohort = customers who had revenue in the prior period
        case when prior_mrr > 0 then 1 else 0 end as is_in_starting_cohort,

        -- the cohort's current revenue (0 for those who fully churned)
        case when prior_mrr > 0 then current_mrr else 0 end as cohort_ending_mrr,

        -- movement components (all expressed as positive magnitudes)
        case
            when prior_mrr > 0 and current_mrr > prior_mrr
            then current_mrr - prior_mrr else 0
        end as expansion_mrr,
        case
            when prior_mrr > 0 and current_mrr > 0 and current_mrr < prior_mrr
            then prior_mrr - current_mrr else 0
        end as contraction_mrr,
        case
            when prior_mrr > 0 and current_mrr = 0
            then prior_mrr else 0
        end as churned_mrr,
        case
            when prior_mrr = 0 and current_mrr > 0
            then current_mrr else 0
        end as new_mrr

    from with_prior

),

-- aggregate to the metric grain. The combined roll-up is produced by re-running
-- the same aggregation with the source dimension collapsed.
aggregated as (

    select
        billing_month,
        source_system,
        sum(prior_mrr) as starting_mrr,
        sum(cohort_ending_mrr) as cohort_ending_mrr,
        sum(expansion_mrr) as expansion_mrr,
        sum(contraction_mrr) as contraction_mrr,
        sum(churned_mrr) as churned_mrr,
        sum(new_mrr) as new_mrr,
        sum(current_mrr) as total_ending_mrr,
        -- customer-count bridge: existing_bop - churned + new = total_eop
        sum(is_in_starting_cohort) as existing_customers_bop,
        sum(case when prior_mrr > 0 and current_mrr = 0 then 1 else 0 end) as churned_customers,
        sum(case when prior_mrr > 0 and current_mrr > prior_mrr then 1 else 0 end) as expanded_customers,
        sum(case when prior_mrr > 0 and current_mrr > 0 and current_mrr < prior_mrr then 1 else 0 end) as contracted_customers,
        sum(case when prior_mrr = 0 and current_mrr > 0 then 1 else 0 end) as new_customers,
        sum(case when current_mrr > 0 then 1 else 0 end) as total_customers_eop
    from classified
    group by 1, 2

    union all

    select
        billing_month,
        'combined' as source_system,
        sum(prior_mrr) as starting_mrr,
        sum(cohort_ending_mrr) as cohort_ending_mrr,
        sum(expansion_mrr) as expansion_mrr,
        sum(contraction_mrr) as contraction_mrr,
        sum(churned_mrr) as churned_mrr,
        sum(new_mrr) as new_mrr,
        sum(current_mrr) as total_ending_mrr,
        -- customer-count bridge: existing_bop - churned + new = total_eop
        sum(is_in_starting_cohort) as existing_customers_bop,
        sum(case when prior_mrr > 0 and current_mrr = 0 then 1 else 0 end) as churned_customers,
        sum(case when prior_mrr > 0 and current_mrr > prior_mrr then 1 else 0 end) as expanded_customers,
        sum(case when prior_mrr > 0 and current_mrr > 0 and current_mrr < prior_mrr then 1 else 0 end) as contracted_customers,
        sum(case when prior_mrr = 0 and current_mrr > 0 then 1 else 0 end) as new_customers,
        sum(case when current_mrr > 0 then 1 else 0 end) as total_customers_eop
    from classified
    group by 1

),

final as (

    select
        {{ dbt_utils.generate_surrogate_key(['billing_month', 'source_system']) }} as nrr_key,
        billing_month,
        source_system,

        -- revenue bridge (all USD)
        round(starting_mrr, 2) as starting_mrr,
        round(expansion_mrr, 2) as expansion_mrr,
        round(contraction_mrr, 2) as contraction_mrr,
        round(churned_mrr, 2) as churned_mrr,
        round(cohort_ending_mrr, 2) as cohort_ending_mrr,
        round(new_mrr, 2) as new_mrr,
        round(total_ending_mrr, 2) as total_ending_mrr,

        -- the headline metrics, as decimals (1.05 = 105%). Null in periods with
        -- no starting base (e.g. the first month of history).
        round(cohort_ending_mrr / nullif(starting_mrr, 0), 4) as net_revenue_retention,
        round((starting_mrr - contraction_mrr - churned_mrr) / nullif(starting_mrr, 0), 4) as gross_revenue_retention,

        -- customer-count bridge for the same cohort logic as the MRR bridge:
        --   existing_customers_bop - churned_customers + new_customers = total_customers_eop
        existing_customers_bop,
        churned_customers,
        new_customers,
        total_customers_eop,
        -- supporting detail (do not enter the NRR ratio; counts are unaffected by
        -- expansion/contraction, which change MRR but not headcount)
        expanded_customers,
        contracted_customers,

        current_timestamp as _generated_at
    from aggregated

)

select * from final
