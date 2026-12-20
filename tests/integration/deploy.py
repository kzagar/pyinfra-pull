import os

from pyinfra.operations import apt, files, server

server.shell(
    name="Create verification marker",
    commands=["echo 'pyinfra-pull-ok' > /tmp/pyinfra-pull-verified"],
)

secret_value = os.environ.get("PYINFRA_TEST_SECRET", "ephemeral-secret-42")
server.shell(
    name="Verify ephemeral secret in env (not on disk)",
    commands=[f"MY_SECRET='{secret_value}' sh -c 'test \"$MY_SECRET\" = \"ephemeral-secret-42\"'"],
)

apt.packages(
    name="Install jq package",
    packages=["jq"],
    update=True,
)

files.template(
    name="Render config template",
    src="/opt/pyinfra-deploy/templates/app.conf.j2",
    dest="/etc/pyinfra-pull-test.conf",
    env_name="integration",
)

files.put(
    name="Upload test file",
    src="/opt/pyinfra-deploy/deploy.py",
    dest="/tmp/pyinfra-pull-uploaded.py",
)

files.put(
    name="Upload large file (exercises SFTP when available)",
    src="/opt/pyinfra-deploy/large.bin",
    dest="/tmp/pyinfra-pull-large.bin",
)
