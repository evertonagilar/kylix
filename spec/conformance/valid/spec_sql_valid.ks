-module(spec_sql_valid).
-export([contact/0, find_contact/0, update_contact/0]).
-export_type([contact/0]).

-record contact_rec { id: integer, name: string, phone: string = "" }.

-sql contact :: #{
    SELECT c.id, c.name, e.nr_fone AS telefone
    FROM contacts c
    LEFT JOIN events e ON e.contact_id = c.id
    WHERE c.user_id = :user_id
}.

-sql find_contact :: #contact_rec{
    SELECT id, name FROM contacts WHERE id = :id
}.

-sql update_contact :: {
    UPDATE contacts SET name = :name WHERE id = :id
}.
