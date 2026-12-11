--
-- PostgreSQL database dump
--

\restrict PAri5THuwJBNECyylJF42CBUbHN5Ou23pK5dhazeAcACFmtQMYenKG1bbQYHeq1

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
-- Name: a$b$c; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public."a$b$c" (
    x integer
);


ALTER TABLE public."a$b$c" OWNER TO postgres;

--
-- Name: z; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.z (
    y integer
);


ALTER TABLE public.z OWNER TO postgres;

--
-- Data for Name: a$b$c; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."a$b$c" (x) FROM stdin;
\.


--
-- Data for Name: z; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.z (y) FROM stdin;
\.


--
-- PostgreSQL database dump complete
--

\unrestrict PAri5THuwJBNECyylJF42CBUbHN5Ou23pK5dhazeAcACFmtQMYenKG1bbQYHeq1

