-- Staging: Stripe invoice line items. One row per line item (1:1 with the source).
-- This is the table that actually holds recurring revenue in Stripe: each line
-- carries the entity FKs (customer, invoice, subscription-if-any), a price_type
-- (recurring vs one_time) and the billing period it covers. A customer can have
-- several lines in a month (plan + add-ons on one invoice, plus one-off invoices
-- for setup fees / overages). Here we:
--   * convert cents -> dollars (cents_to_dollars macro)
--   * convert the native currency -> USD reporting currency (static FX rates)
--   * net out refunds
--   * derive the billing month from the line's period
--   * flag which lines are recurring revenue (price_type = 'recurring' & paid)
-- No rows are dropped here; the intermediate layer filters and aggregates.

with source as (

    select * from {{ source('stripe', 'stripe_transactions') }}

),

renamed as (

    select
        -- ids
        invoice_line_item_id,
        invoice_id,
        customer_id,
        subscription_id,
        lower(customer_email) as customer_email,

        -- what was billed
        product,
        price_type,
        status as payment_status,
        currency,

        -- the period this line bills for; the month it lands in
        cast(period_start as date) as period_start,
        cast(period_end as date) as period_end,
        date_trunc('month', cast(period_start as date)) as billing_month,

        -- FX rate from native currency to the USD reporting currency
        case lower(currency)
            when 'usd' then 1.0
            when 'eur' then {{ var('fx_eur_to_usd') }}
            when 'gbp' then {{ var('fx_gbp_to_usd') }}
        end as fx_rate_to_usd,

        -- amounts: cents -> dollars, then -> USD, netting refunds
        {{ cents_to_dollars('amount') }} as gross_amount,
        {{ cents_to_dollars('amount_refunded') }} as refunded_amount,
        {{ cents_to_dollars('amount - amount_refunded') }} as net_amount,

        -- classification flags
        (status = 'paid') as is_paid,
        -- recurring revenue = a PAID, RECURRING line. One-off lines (setup fees,
        -- usage overages) and failed payments are excluded. Recurrence comes from
        -- price_type, exactly as Stripe's Price object models it.
        (status = 'paid' and price_type = 'recurring') as is_recurring_revenue,

        -- metadata
        cast(to_timestamp(created) as timestamp) as created_at,
        cast(_synced_at as timestamp) as _loaded_at

    from source

),

final as (

    select
        *,
        -- net amount expressed in the USD reporting currency
        round(net_amount * fx_rate_to_usd, 2) as net_amount_usd
    from renamed

)

select * from final
