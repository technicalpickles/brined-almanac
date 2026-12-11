--
-- PostgreSQL database dump
--

\restrict LWZQswnJ2Hshi6c7W577EqhZlU5LLbr6M4KRyu1tjHRqVwSL2N4HxJK8sD0J2ka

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

SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: c; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.c (
    a integer
);


ALTER TABLE public.c OWNER TO postgres;

--
-- Name: TABLE c; Type: COMMENT; Schema: public; Owner: postgres
--

COMMENT ON TABLE public.c IS 'first line
commit messages live here';


--
-- Data for Name: c; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.c (a) FROM stdin;
\.


--
-- PostgreSQL database dump complete
--

\unrestrict LWZQswnJ2Hshi6c7W577EqhZlU5LLbr6M4KRyu1tjHRqVwSL2N4HxJK8sD0J2ka

