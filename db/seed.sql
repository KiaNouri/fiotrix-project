CREATE TABLE IF NOT EXISTS customers (
	id		serial PRIMARY KEY,
	name		text NOT NULL,
	email		text NOT NULL UNIQUE,
	created_at	timestamptz NOT NULL DEFAULT now()
);

TRUNCATE customers RESTART IDENTITY;

INSERT INTO cutomers (name, email)
SELECT 
	'Customer ' || g,
	'customer' || g || '@example.com'
FROM generate_series(1, 1000) AS g;
