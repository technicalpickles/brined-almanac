--
-- PostgreSQL database dump
--

\restrict UvsT3UgRSWJAXJAVgs1dCqW0GnB43trMSJqxidByo6ZjybJ543hEevK0AY9NOlX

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
-- Name: f(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.f() RETURNS integer
    LANGUAGE plpgsql
    AS $$
BEGIN
  RETURN 1;
END;
$$;


ALTER FUNCTION public.f() OWNER TO postgres;

--
-- PostgreSQL database dump complete
--

\unrestrict UvsT3UgRSWJAXJAVgs1dCqW0GnB43trMSJqxidByo6ZjybJ543hEevK0AY9NOlX

