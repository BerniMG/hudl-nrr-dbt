# Net Revenue Retention (NRR), Definitions & Business Rules

> Source-of-truth definition of NRR for the unified Hudl + acquired-company
> revenue model. This document is authoritative: if a query or dashboard
> disagrees with the rules here, the rules here win.

---

## 1. Plain-language definition

**Net Revenue Retention** measures how much recurring revenue the company keeps
and grows from the customers it **already had**, over a period, *ignoring any
revenue from brand-new customers*. It answers: "If we had signed zero new
customers this period, would our recurring revenue have gone up or down?"

- **NRR > 100%** → the existing base grew on its own (expansion outweighs losses). This is the healthy SaaS signal.
- **NRR = 100%** → the existing base was perfectly retained.
- **NRR < 100%** → the existing base shrank (churn/contraction outweighs expansion).

NRR is reported as a decimal in the data (`1.05` = 105%).

---



## 2. The formula

For a given period (e.g. a month), over the **cohort of customers who had
recurring revenue in the prior period**:

```
NRR = (starting_mrr + expansion_mrr − contraction_mrr − churned_mrr) / starting_mrr
```

Equivalently, the numerator is the **cohort's ending MRR** , the current-period
MRR of exactly those customers who existed in the prior period:

```
NRR = cohort_ending_mrr / starting_mrr
```

Both forms are identical by construction and this is asserted in the model
(`starting + expansion − contraction − churn == cohort_ending`). New-customer
revenue is **never** in the numerator or denominator.

---



## 3. The four components (the "revenue bridge")

All components are stored as **positive magnitudes** in `fct_nrr` and measured
against the prior period (`nrr_lookback_months`, default = 1 month).


| Component        | Definition                                                                                                 | Condition (prior vs current MRR)                              |
| ---------------- | ---------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------- |
| **Starting MRR** | Recurring revenue of the cohort at the start of the period (the denominator / retention base).             | `prior_mrr > 0`                                               |
| **Expansion**    | Increase in MRR from existing customers (upsell, seat growth, added product, price increase).              | `prior_mrr > 0` and `current > prior` → `current − prior`     |
| **Contraction**  | Decrease in MRR from existing customers who are **still paying** (downgrade, fewer seats, partial refund). | `prior_mrr > 0` and `0 < current < prior` → `prior − current` |
| **Churn**        | MRR lost from customers who dropped to **zero** (full cancellation, suspension, fully refunded).           | `prior_mrr > 0` and `current = 0` → `prior`                   |
| **New business** | MRR from customers who were **not** in the prior period. **Reported but excluded from NRR.**               | `prior_mrr = 0` and `current > 0` → `current`                 |


A single customer contributes to **exactly one** of expansion / contraction /
churn in a period (or none, if flat), plus possibly new business if they are new.

**Companion customer counts.** `fct_nrr` also carries a parallel head-count
bridge: `existing_customers_bop` (the cohort the ratio is computed on),
`churned_customers`, `new_customers` (excluded from NRR), and
`total_customers_eop`, which satisfy
`existing_customers_bop − churned_customers + new_customers = total_customers_eop`.
Expansion and contraction move MRR but not the head count, so they have no effect
on this identity (`expanded_customers` / `contracted_customers` are reported as
supporting detail only).

---



## 4. Related metric: Gross Revenue Retention (GRR)

```
GRR = (starting_mrr − contraction_mrr − churned_mrr) / starting_mrr
```

GRR is NRR **without** the expansion credit. It measures pure leakage and is
therefore **always ≤ NRR** and **capped at 100%**. Use GRR to see how much you
lose before any upsell; use NRR to see net health including growth.

---



## 5. Grain & lookback window

- **Grain of** `fct_nrr`**:** one row per `billing_month` × `source_system`.
- `source_system` ∈ `{'zuora', 'stripe', 'combined'}`. `combined` **is the
unified post-acquisition view** and is the default for company-wide NRR.
- **Lookback:** controlled by the `nrr_lookback_months` var. Default `1`
(month-over-month). Set to `12` for trailing-twelve-month NRR once ≥13 months
of history exist. NRR is **not annualised** by default , a monthly NRR of
0.99 is a monthly figure, not yearly.

---



## 6. Edge cases & business rules (read before interpreting numbers)

1. **First period of history has no NRR.** In the earliest month every customer
  is "new" (no prior period), so `starting_mrr = 0` and NRR is `NULL`
   (division by zero is guarded). This is correct, not a bug.
2. **New business is excluded by design.** A great month for new logos does
  **not** lift NRR. Look at `new_mrr` separately for growth from new customers.
3. **Re-activation after a gap counts as new business**, not negative churn. A
  customer who churns and later returns appears as churn in the gap month and
   as new business when they return. (Documented limitation; a dedicated
   reactivation component could be added if finance needs it.)
4. **Suspensions are treated as churn** from the suspension month, because
  suspended subscriptions stop billing. If the customer resumes, that resumption
   is treated as new business (see #3).
5. **One-time charges are never recurring revenue.** Zuora `OneTime` charges
   (e.g. implementation/setup fees) and Stripe one-off invoice lines (setup fees,
   usage overages, `price_type = 'one_time'`) are excluded from MRR entirely.
   Failed Stripe payments are excluded too.
6. **Refunds reduce recurring revenue.** A Stripe charge net of a partial refund
  is a contraction that month; a fully-refunded charge nets to zero and reads
   as churn that month.
7. **Cancellation does not erase history.** A subscription that later cancels
  still counts its revenue for every month it was live. Cessation is driven by
   the charge's effective-date window, not by the current status label.
8. **Billing cadence is normalised to monthly.** Annual Zuora contracts are
  divided by 12 to an MRR; the full annual value is never booked into a single
   month.
9. **Currencies are converted to USD** using static FX rates (see
  `semantic_layer.md`). All MRR and NRR figures are USD.
10. **No customer overlap between sources.** The acquisition is recent and the
  two customer bases are disjoint, so a customer belongs to exactly one
    `source_system`. The `combined` view is a clean sum with no de-duplication.
    If overlap arose later, an identity-resolution mapping would be required
    before the `combined` roll-up could be trusted.

---



## 7. Worked example (from the current mock data, combined view)


| Month   | Starting MRR | Expansion | Contraction | Churn | New   | Cohort Ending | NRR   |
| ------- | ------------ | --------- | ----------- | ----- | ----- | ------------- | ----- |
| 2025-08 | 138,590      | 129       | 3,339       | 0     | 0     | 135,379       | 0.977 |
| 2025-11 | 135,983      | 0         | 0           | 5,799 | 0     | 130,184       | 0.957 |
| 2026-04 | 120,750      | 79        | 0           | 323   | 5,829 | 120,506       | 0.998 |


Reading these: 2025-08 dips to 0.977 on a $3,339 contraction (Metro downgrades
its Sportscode seats); 2025-11 dips to 0.957 on a $5,799 churn (Summit cancels).
The most instructive row is 2026-04: the company signed **$5,829 of new business**
(Lakeshore University), yet NRR is still only 0.998, because new business is
**excluded** from NRR by definition. To see that growth you look at `new_mrr`
and `new_customers`, not at NRR.