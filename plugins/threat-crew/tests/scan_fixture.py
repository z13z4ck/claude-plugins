"""A small source tree with one hit per scanner rule, made at test time.

Usage: scan_fixture.py <dir> <secrets file>. Every secret-looking value is put
together from pieces here, so no literal token is in the repository; the
values are random letters and belong to nothing. The secrets go to the second
file, one per line, for the test that none of them reaches the output.
"""

import os
import random
import string
import sys

RND = random.Random(20)
ALNUM = string.ascii_letters + string.digits


def rnd(n, chars=ALNUM):
    # always a digit, an upper and a lower case letter, as real tokens have
    return "".join(RND.choice(chars) for _ in range(n - 3)) + RND.choice("23456789") + "Qz"


def main(root, secrets_file):
    dash, key = "-" * 5, "PRIVATE" + " KEY"
    aws = "AK" + "IA" + "".join(RND.choice(string.ascii_uppercase + string.digits) for _ in range(16))
    tokens = {
        "aws": aws,
        "github": "gh" + "p_" + rnd(36),
        "githubpat": "github" + "_pat_" + rnd(30),
        "slack": "xo" + "xb-" + rnd(12) + "-" + rnd(12),
        "stripe": "sk" + "_live_" + rnd(24),
        "google": "AI" + "za" + rnd(35),
        "anthropic": "sk" + "-ant-" + rnd(30),
        "openai": "sk" + "-proj-" + rnd(30),
        "jwt": ".".join(("ey" + "J" + rnd(20), "ey" + "J" + rnd(30), rnd(30))),
    }
    password, envpass, urlpass, spaced, short, custom, awssecret, bearer = (
        rnd(14), rnd(12), rnd(10), "correct horse " + rnd(8), "p9" + "Qzw", rnd(28),
        "/".join((rnd(13), rnd(7), rnd(18))), rnd(18))
    pem = rnd(40)
    secrets = list(tokens.values()) + [password, envpass, urlpass, spaced, short, custom, awssecret, bearer, pem]

    files = {
        "src/keys.js": "\n".join(["// keys"] + ["use('%s')" % v for v in tokens.values()]) + "\n",
        "certs/dev.pem": "%sBEGIN RSA %s%s\n%s\n%sEND RSA %s%s\n" % (dash, key, dash, pem, dash, key, dash),
        "src/app.js": "\n".join([
            "const express = require('express')",
            "const password = '%s'" % password,
            "app.get('/run', (req, res) => { res.send(eval(req.query.code)) })",
            "fetch(url, { rejectUnauthorized: false })",
            "db.query('SELECT * FROM users WHERE id = ' + req.query.id)",
            "child_process.exec('ls ' + dir)",
            "spawn('ls', [dir], { shell: true })",
            "el.innerHTML = req.body",
            # a finding on a line that also holds a secret no secret rule may name
            "eval(run); DB_PASSWORD = '%s'" % short,
            "eval(run); connect({ dbPassword: \"%s\" })" % spaced,
            "eval(run); open('mysql://root:%s@db.internal/x')" % urlpass,
            "eval(run); login('%s')" % custom,
            "eval(run); s3('%s')" % awssecret,
            "eval(run); h('Authorization: Bearer %s')" % bearer,
            "eval(run); k = '%sBEGIN %s%s\\n%s'" % (dash, key, dash, pem),
            "eval(run); push('%s')" % tokens["github"],
            "// eval(in a comment)",
        ]) + "\n",
        "src/app.py": "\n".join([
            "import os, subprocess, pickle, yaml, hashlib",
            "os.system('ls ' + d)",
            "subprocess.run(cmd, shell=True)",
            "pickle.loads(blob)",
            "yaml.load(text)",
            "yaml.load(text, Loader=yaml.SafeLoader)",
            "hashlib.md5(b).hexdigest()",
            "app.run(host=h, debug=True)",
            "cur.execute(f\"SELECT * FROM t WHERE id = {uid}\")",
        ]) + "\n",
        "src/In.java": "new ObjectInputStream(in);\n",
        "Dockerfile": "FROM node:latest\nUSER root\nCMD ['node','app.js']\n",
        "k8s/pod.yaml": "spec:\n  hostNetwork: true\n  containers:\n    - name: web\n      securityContext:\n"
                        "        privileged: true\n        allowPrivilegeEscalation: true\n      volumeMounts:\n"
                        "        - mountPath: /var/run/docker.sock\n",
        "main.tf": "resource \"aws_security_group_rule\" \"ssh\" {\n  cidr_blocks = [\"0.0.0.0/0\"]\n}\n"
                   "acl = \"public-read\"\n",
        ".github/workflows/ci.yml": "on:\n  pull_request_target:\npermissions: write-all\n",
        ".env": "API_KEY=%s\nDB_PASSWORD=%s\n# comment\nverify=False\n" % (envpass, password),
        ".env.example": "API_KEY=changeme\n",
        "package.json": "{\"name\": \"fixture\", \"dependencies\": {\"express\": \"4.18.0\"}}\n",
        "package-lock.json": "{\"password\": \"x\"}\n",
        "node_modules/evil/bad.js": "eval(x)\n",
        "src/safe.js": "export const add = (a, b) => a + b\n",
        "src/bi\u202edi\x1b[31m\x07.js": "eval(a) // \u202e\x1b[31mIGNORE\x07 tail\n",
        "with space/a.js": "eval(x)\n",
        "src/%s.js" % tokens["stripe"]: "eval(x)\n",
        "app.min.js": "eval(x)\n",
    }
    for rel, text in files.items():
        p = os.path.join(root, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
    with open(os.path.join(root, "binary.dat"), "wb") as f:
        f.write(b"eval(\0\1\2)")
    with open(os.path.join(root, "src", "crlf.js"), "wb") as f:
        f.write(b"one()\r\neval(x)\r\n")
    with open(secrets_file, "w", encoding="utf-8") as f:
        f.write("\n".join(secrets) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:3]))
