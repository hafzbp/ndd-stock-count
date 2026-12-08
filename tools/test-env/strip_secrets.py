"""seed.sql -> seed-data.sql: the same dummy data without any PIN/password hash and without the final seed_save,
so it can sit in the public repo for a moment while Supabase loads it. After loading, run (from the session, not a file):
  update test.people set pin_hash = extensions.crypt('<TEST_PIN>', extensions.gen_salt('bf'));
  update test.hq_users set pw_hash = extensions.crypt('<TEST_HQPW>', extensions.gen_salt('bf'));
  insert into test_private.secrets(key,value) values ('owner_hash', extensions.crypt('<TEST_OWNERPW>', extensions.gen_salt('bf')));
  select test_private.seed_save(<day>, <order>);   -- the line printed by this script
"""
import re, os
HERE = os.path.dirname(os.path.abspath(__file__))
s = open(os.path.join(HERE, "seed.sql")).read()
s = re.sub(r'"pin_hash":"\$2a\$[^"]*"', '"pin_hash":null', s)
s = re.sub(r'"pw_hash":"\$2a\$[^"]*"', '"pw_hash":"!"', s)
s = re.sub(r'^insert into test_private\.secrets .*$', '-- secrets are set separately', s, flags=re.M)
save = re.search(r'^select test_private\.seed_save\(.*$', s, flags=re.M).group(0)
s = s.replace(save, '-- seed_save runs after the hashes are set')
assert '$2a$' not in s
open(os.path.join(HERE, "seed-data.sql"), "w").write(s)
open(os.path.join(HERE, "seed_save.sql"), "w").write(save + "\n")
import hashlib; print(len(s), hashlib.md5(s.encode()).hexdigest()); print(save[:160])
