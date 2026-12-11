--
-- PostgreSQL database dump
--

\restrict FnyJ0ct7fd3DFcWkLjTEr1YThPruy875CQJXrDWO5jGpJSdUeUhplFpJhWcrtIb

-- Dumped from database version 17.11
-- Dumped by pg_dump version 17.11

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: 16401; Type: BLOB METADATA; Schema: -; Owner: postgres
--

SELECT pg_catalog.lo_create('16401');

ALTER LARGE OBJECT 16401 OWNER TO postgres;

--
-- Data for Name: 16401; Type: BLOBS; Schema: -; Owner: postgres
--

BEGIN;

SELECT pg_catalog.lo_open('16401', 131072);
SELECT pg_catalog.lowrite(0, '\x68656c6c6f');
SELECT pg_catalog.lo_close(0);

COMMIT;

--
-- PostgreSQL database dump complete
--

\unrestrict FnyJ0ct7fd3DFcWkLjTEr1YThPruy875CQJXrDWO5jGpJSdUeUhplFpJhWcrtIb

