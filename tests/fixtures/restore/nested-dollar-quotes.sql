--
-- PostgreSQL database dump
--

\restrict vGvVeEMHLBEOU3vJsjXV6VyPnPgb9a2QDGcEl6FzIEwCi2nFzHz3hMuCaOtuFbh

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
-- Name: g(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.g() RETURNS void
    LANGUAGE plpgsql
    AS $_$
BEGIN
  EXECUTE $$
COMMIT stuff
$$;
END;
$_$;


ALTER FUNCTION public.g() OWNER TO postgres;

--
-- PostgreSQL database dump complete
--

\unrestrict vGvVeEMHLBEOU3vJsjXV6VyPnPgb9a2QDGcEl6FzIEwCi2nFzHz3hMuCaOtuFbh

