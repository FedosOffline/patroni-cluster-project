CREATE TABLE customers AS
SELECT
    g                                                                                   AS id,
    'Customer' || g                                                                     AS name,
    'user' || g || '@example.com'                                                       AS email,
    (ARRAY['Moscow', 'Novosibirsk', 'Saint-Petersburg', 'Almaty', 'Berlin'])[1 + g % 5] AS city
FROM generate_series(1, 200000) AS g;

CREATE TABLE events (
    id          bigint,
    customer_id int,
    created_at  timestamptz,
    payload     text
);