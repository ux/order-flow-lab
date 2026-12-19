---
name: database-inspection
description: Inspect effective PostgreSQL session settings,
  transaction isolation, and database timeouts.
---

Run the following command from the repository root:

    RAILS_ENV=test bin/rails runner .agents/skills/database-inspection/scripts/inspect.rb

Interpret the returned settings in the context of the current task.

Distinguish observed configuration from assumptions about
other environments.

Do not modify database configuration or application files.
