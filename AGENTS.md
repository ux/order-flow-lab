# OrderFlow Lab

## Engineering principles

- Establish whether a change is needed and distinguish required outcomes from proposed implementations.
- Prefer simple, readable designs and idiomatic Rails mechanisms.
  When extending existing code, reconsider the overall design,
  unify conceptually equivalent behavior where it reduces complexity,
  and eliminate redundant code, state, and abstractions rather than
  accumulating special cases.
- Eliminate unnecessary complexity rather than hiding it behind abstractions.
- Preserve correctness, transaction atomicity, and concurrency invariants.
- Question whether requirements, defensive checks, and support for speculative edge cases justify their complexity. Do not silently discard explicit requirements.
- Organize code around meaningful operations and make their high-level flow easy to follow. Extract methods and introduce files when they define a distinct responsibility.
- Pass data explicitly through arguments and return values. Limit mutation, give mutable state a clear owner, and scope state, side effects, and resources to the operations that need them.
- Define contracts for success, failure, and partial results where applicable. Return only data callers need.
- Keep operation execution, result data, and reporting logically separate. Keep meaningful results separate from diagnostic output.
- Group conceptually related data into cohesive structures.
  Avoid redundant representations and unnecessary intermediate state
  that increase cognitive load.
- Prefer single quotes in Ruby unless double quotes are needed.

## Architecture

- **Controllers** handle HTTP concerns only. Keep business logic and persistence orchestration outside controllers.
- **Models** focus on associations, persistence, and simple domain behavior.
- **Business operations** encapsulate workflows and state transitions in cohesive classes or modules. Prefer straightforward `call` orchestration with cohesive private methods. Do not use callbacks to orchestrate business workflows.
- **CLI tools** send results to stdout and diagnostics, progress, and errors to stderr. Use meaningful exit codes for execution status.

## Working agreement

- Before significant changes, identify essential invariants and the simplest viable design.
- Delegate bounded research or independent reviews to subagents when they provide clear value.
- Run relevant tests and report behavioral changes.
- Do not commit unless explicitly requested.
