{#
    Stripe stores monetary amounts as integer cents. Convert to a dollar
    (major-unit) decimal. Centralised so every model converts consistently.
    The column expression is wrapped in parentheses so callers can safely pass a
    compound expression (e.g. 'amount - amount_refunded') without the division
    binding tighter than intended.
#}
{% macro cents_to_dollars(column_name, precision=2) %}
    round(({{ column_name }}) / 100.0, {{ precision }})
{% endmacro %}
