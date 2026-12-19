# OrderFlow Lab

## Engineering principles

- Prioritize readability, simplicity, and minimal complexity.
- Eliminate unnecessary complexity rather than hiding it behind abstractions.
- Prefer idiomatic Rails and existing framework mechanisms over custom infrastructure.
- Question unnecessary requirements, defensive checks, and speculative edge cases.
- Preserve correctness, transaction atomicity, and concurrency invariants.
- Organize code around meaningful operations rather than implementation mechanics.
- Make high-level execution flow readable without inspecting implementation details.
- Prefer cohesive methods with explicit inputs and outputs over long procedural blocks.
- Extract methods to establish meaningful responsibilities, not merely to wrap statements or reduce method length.
- Keep resource lifetimes and side effects scoped to the operations that require them.
- Prefer single quotes in Ruby unless double quotes are needed.

## Architecture

- **Controllers:** Handle HTTP concerns only. No business logic or persistence orchestration.
- **Models:** Keep lean, focused on associations, persistence, and simple domain behavior.
- **Business operations:** Encapsulate workflows and state transitions in cohesive classes or modules.
- Prefer explicit data flow through method arguments and return values over shared mutable context.
- Minimize mutation and localize side effects. Mutable state is acceptable when ownership and lifetime are clear.
- Prefer straightforward `call` orchestration with cohesive private methods over unnecessary workflow machinery.
- Keep operation results limited to data required by callers.
- Introduce files when they establish meaningful responsibility boundaries, not merely to distribute code.
- Do not use callbacks to orchestrate business workflows.

## Working agreement

- Before significant changes, identify essential invariants and the simplest viable design.
- Delegate bounded research or independent reviews to subagents when they provide clear value.
- Run relevant tests and report behavioral changes.
- Do not commit unless explicitly requested.
