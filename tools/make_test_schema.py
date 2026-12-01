"""Build the TEST environment's schema from sql/*.sql.

Every object in public/private is created again in test/test_private, so the test
environment runs the very same functions on its own data inside the live database.
Usage: python3 tools/make_test_schema.py > /tmp/test_schema.sql
Drop it again with:  drop schema test cascade; drop schema test_private cascade;
"""
import glob, os, re, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

def convert(sql):
    sql = re.sub(r"insert into storage\.buckets.*?;", "-- (bucket exists already)", sql, flags=re.S | re.I)
    sql = re.sub(r"\bprivate\.", "test_private.", sql)
    sql = re.sub(r"\bpublic\.", "test.", sql)
    sql = re.sub(r"\bschema (if not exists )?private\b", r"schema \1test_private", sql)
    sql = re.sub(r"\bschema (if not exists )?public\b", r"schema \1test", sql)
    sql = sql.replace("schemaname = 'public'", "schemaname = 'test'")
    return sql

out = ["create schema if not exists test;", "grant usage on schema test to anon, authenticated, service_role;"]
for f in sorted(glob.glob(os.path.join(ROOT, "sql", "[0-9]*.sql"))):
    out.append(f"-- ===== {os.path.basename(f)}")
    out.append(convert(open(f).read()))
out.append("grant all on all tables in schema test to service_role;")
out.append("grant all on all sequences in schema test to service_role;")
out.append("insert into test.settings (key, value) values ('env', '\"test\"') on conflict (key) do update set value = excluded.value;")
sys.stdout.write("\n".join(out) + "\n")
