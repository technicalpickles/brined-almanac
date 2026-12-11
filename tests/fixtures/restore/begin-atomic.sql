--
-- PostgreSQL database dump
--

\restrict PS2VlOTgWwBdiFj21daPLglPuBsg6BBhYsBlL6ESUlKpnG6lsF39PqElZuIWwsM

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
-- Name: h(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.h() RETURNS integer
    LANGUAGE sql
    BEGIN ATOMIC
 SELECT 1;
END;


ALTER FUNCTION public.h() OWNER TO postgres;

--
-- PostgreSQL database dump complete
--

\unrestrict PS2VlOTgWwBdiFj21daPLglPuBsg6BBhYsBlL6ESUlKpnG6lsF39PqElZuIWwsM

