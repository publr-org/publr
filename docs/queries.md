# Queries

Content is read with GROQ, the query language at [spec.groq.dev](https://spec.groq.dev).
A query asks for records and shapes the answer, nested records included. Publr reads
only what a filter can match: its `_type`, `_id` and `field == value` clauses are looked
up through indexes, so `*[_type == "variant" && product == ^._id]` inside a product reads
that product's variants, not every variant.

```
publr record query --query '*[_type == "product" && slug == $slug][0]{
  title,
  "variants": *[_type == "variant" && product == ^._id] | order(price.GBP) {
    title, price, "product": product->title
  }
}' --params '{"slug":"earl-grey"}'
```

The same operation is `GET /api/record.query?query=…&params=…`.

## What a query can say

All of GROQ as specified in GROQ-1.revision5: filters, projections with `...` and
conditional `=>` entries, traversals (`items[]`, `items[0]`, `items[2..5]`, `items[-1]`),
`->` (`author->name`, `chapters[]->{ title }`), `^` to outer scopes, `$params`,
arithmetic, `match`, `in` with arrays and ranges, `| order(...)` and `| score(...)`, and
the functions: `count`, `coalesce`, `select`, `defined`, `length`, `references`, `round`,
`string`, `lower`, `upper`, `dateTime`, `now`, `boost`, and the `array::`, `string::`,
`math::` and `dateTime::` namespaces.

`order(...)` by an encrypted field, or by a field of a record in a vault, is refused
(`SealedField`): what is sealed is never sorted by. Its title, slug and references can be.

Not supported, on purpose: the extensions (Portable Text, geo, documents), custom
functions, delta mode with `diff::` and `delta::`, and the vendor functions `identity()`
and `path()`. A query using them is refused, saying so.

References are record ids: `product == ^._id` compares them, and `->` follows a string id
as it follows `{ "_ref": id }`. A record is its fields with `_id`, `_type`, `_createdAt`,
`_updatedAt` and, for content, `status` as stored (`published`, `checkout.placed`):
`count(*[_type == "checkout.order" && status == "checkout.placed"])`.

## What it reads

A query reads only what the caller may read, decided where the statement is built, at
every level of nesting:

- **Types.** The types the caller's access reaches; a visitor's are the public ones. A
  query naming a type out of reach is refused (`Denied`).
- **Statuses.** `perspective: all`, the default, reads every status the caller's access
  allows; `perspective: published` reads live records only, and is a visitor's and a site
  page's only one.
- **Copies.** A signed-in caller reads each record's latest copy: its pending changes when
  it has some, else its live document, matched, ordered and returned alike. A visitor, and
  a page drawn for one, read live documents only; a preview reads the latest.
- **Terms.** A taxonomy's terms are documents of its handle, `*[_type == "section"]`:
  `_id`, `_type`, the times, `status` and the taxonomy's fields (`name`, `slug`), read as
  `term list` lets the caller (a visitor's: live terms of public taxonomies). A record's
  terms field holds their ids, so `section[]->name` follows them and
  `*[_type == "dish" && $id in section]` finds the records filed under one, through the
  index of terms: only those are read, and a parent term finds only its own. In a
  hierarchical taxonomy `parent` is the id of the term above (`parent->name` follows it),
  null at the root and under a term the caller does not read, so
  `*[_type == "section" && !defined(parent)]{ name, "children": *[_type == "section" &&
  parent == ^._id]{ name } }` draws the tree. A query naming a taxonomy out of reach is
  refused, as a type is.
- **Fields.** A field the caller's access hides is as if the type had none.
- **Own records.** Access limited to one's own records reads only those.

A reference to a record the caller may not read stands in its place as
`{ "restricted": true, "type": "assessment", "reason": "sign_in", "message": "Sign in to
see this content" }`: `reason` is `sign_in` (its access is closed to someone not signed
in), `access` (signed in without access, or roles that do not reach it), `not_shared` (its
type is not shared
with the app the query is for) or `deleted` (in the trash or gone for good), `type`
empty when it is gone. Nothing else of the record is said. A reference to a record not
published yet, for a caller who reads live records only, is `null`, and the answer's
`problems` names the record and why:

```
{ "result": [{ "title": "Orphan", "by": null }],
  "problems": [{ "id": "…", "reason": "status",
                 "message": "a reference to … was made null: it is not published, …" }] }
```

## Limits

A query is at most 16 KiB and nests at most 48 deep. Its answer is at most 2 MiB, and it
may do a fixed amount of work: about a second for a page or a person, a plugin's own CPU
limit for a plugin. Past either it is refused (`TooLarge`, `TooMuchWork`) with what to
change: narrower filters, or a slice. `publr record query` reads a list of records with no
slice a page at a time, so it answers every record the query matches.
