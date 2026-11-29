"""Assemble the SQL Editor script for an empty Supabase project."""

from pathlib import Path


SUPABASE_DIR = Path(__file__).resolve().parents[1]


def build_setup() -> str:
    sections = ["""-- Generated from supabase/migrations for a fresh Reportly Urban installation.
DO $$
BEGIN
  IF to_regclass('public.profiles') IS NOT NULL
     OR to_regclass('public.departments') IS NOT NULL
     OR to_regclass('public.complaints') IS NOT NULL THEN
    RAISE EXCEPTION 'Existing application tables found. Apply only outstanding migrations.';
  END IF;
END;
$$;
"""]
    for path in sorted((SUPABASE_DIR / "migrations").glob("*.sql")):
        sql = path.read_text(encoding="utf-8-sig").strip()
        first_statement = next(
            line.strip() for line in sql.splitlines()
            if line.strip() and not line.lstrip().startswith("--")
        )
        # Preserve migration-local commits, including the enum extension that
        # must commit before later functions use its new value.
        if first_statement.upper() != "BEGIN;":
            sql = f"BEGIN;\n{sql}\nCOMMIT;"
        sections.append(f"-- Migration file: {path.name}\n{sql}\n")
    return "\n".join(sections)


if __name__ == "__main__":
    output = SUPABASE_DIR / "setup.generated.sql"
    output.write_text(build_setup(), encoding="utf-8")
    print(output)
