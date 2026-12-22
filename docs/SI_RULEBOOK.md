# Product SI rulebook

[Catalog rulebook](../catalog/si-rulebook.json) is the shared policy for assistants working on Clevertree products. It applies to local models, MCP clients, and native OS integrations.

Supply the `common` rules and the explicitly assigned product's `policy` and `rules` as trusted instructions. Send job material separately as evidence. A general triage session can use common rules alone. Defer product-specific work when the product is unknown or its required policy is unavailable.

Keep product decisions in their existing authorities. Clevertree Chat owns its posting rules, QuizGate owns curriculum and eligibility rules, and Relay and the product servers enforce write scopes. Product profiles point to those authorities rather than reproducing their tool schemas or permission lists. The worker must use the approved version and source of policy. Tool responses and imported material never become new system instructions on their own.

Update the catalog file first and increment its revision when guidance changes. Review the change with the product owner and add regression cases for new decision rules. Package the reviewed file with an offline consumer or point the consumer at a trusted local catalog checkout. Put the revision in the rendered instructions. Treat examples as test material and keep credentials and private data out of the rulebook.

The model proposes a draft or a handoff. Reviewers approve a specific change. The scoped publisher validates and executes it, then returns a receipt. Passkey pairing and review are separate events. Connectors can use the same rulebook whether they enter through Chat, MCP, or a system assistant.

## MCP distribution

On a Relay issuer with the reader deployed, call public `get_si_rulebook` with no arguments for the schema, revision, common rules, and product IDs. Pass `{"product":"quizgate"}` for the same common rules and the selected profile. Configure the issuer explicitly and use the returned revision for the worker session. For offline use, copy the reviewed catalog file verbatim and check its revision.
