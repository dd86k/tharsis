# Tharsis

A self-hosted Git forge written in D, highly inspired by
[Kallithea](https://kallithea-scm.org/). It has accounts, public and private
repositories, forks, issues, pull requests with reviews, code search, blame, releases with files,
downloads as `.tar.gz` or `.zip`, Atom feeds, and cloning and pushing over HTTP and SSH.
Pages work without JavaScript.

It is in early development, and there is no release yet.

## Building

Needs a D compiler, DUB, Git 2.38 or later, and the development files of OpenSSL
and SQLite (`libssl-dev` and `libsqlite3-dev` on Debian).

```
dub build
```

## Running

Create an admin account, then start the server on <http://127.0.0.1:8080>:

```
./tharsis --data ~/forge --admin NAME
./tharsis --data ~/forge
```

Admins create the accounts of others. New repositories are private at first.

Once logged in, the first page has the pull requests waiting for your review, those you
opened, the open issues that concern you, and your repositories. Visitors get the home page
there, which is also at `/about`.

To only look at the repositories in a folder, without accounts or pushing:

```
./tharsis --browse ~/projects
```

Pushes cannot delete the default branch or rewrite its history. Owners can protect more
branches in the settings of a repository, or stop protecting them.

Whoever can read a repository can open issues there and comment. Issues are written `#1`, and
pull requests `!1`, each with numbers of their own. Descriptions, comments, release notes, and
commit messages link to them that way. Owners can turn issues off in the settings, and forks
start without them.

Whoever can push can make a release out of a tag, and upload files to it. Those are up to
1 GiB at once, see `--max-upload`.

Changelogs, also of a single branch, folder, or file, and tags have Atom feeds to follow in a
feed reader. For private repositories, the reader has to send your name and an access token,
using HTTP Basic authentication.

Access tokens are for Git over HTTPS and feed readers, so that scripts and credential helpers
do not need your password. Create them in your account, then use one wherever Git asks for a
password. They only read unless you let them push, expire after 90 days unless you choose
otherwise, and cannot log in to the pages. Changing your password does not remove them.

See `--help` for all options.

## Hosting

Passwords need HTTPS, which is up to a proxy in front. Leave `--host` as it is, so
that only the proxy can connect.

With Caddy, and `--visitor-header X-Forwarded-For`:

```
git.example.org {
	reverse_proxy 127.0.0.1:8080
}
```

With nginx, and `--visitor-header X-Real-IP`:

```
location / {
	proxy_pass http://127.0.0.1:8080;
	proxy_http_version 1.1;
	proxy_set_header Host $http_host;
	proxy_set_header X-Real-IP $remote_addr;
	proxy_set_header X-Forwarded-Proto $scheme;
	client_max_body_size 1g;
}
```

### SSH

Users add their public keys in their account, then clone and push without a password.
This needs OpenSSH, and does not work on Windows.

Tharsis has to run as a user of its own, here `git`, with a shell such as `/bin/sh`.
sshd only runs programs that nobody but root can change, so install it as root to
`/usr/local/bin`. Then add to the end of `/etc/ssh/sshd_config`, and reload sshd:

```
Match User git
	AuthorizedKeysCommand /usr/local/bin/tharsis --data /home/git/forge --ssh-key %k
	AuthorizedKeysCommandUser git
	AuthorizedKeysFile none
	AuthenticationMethods publickey
	AcceptEnv GIT_PROTOCOL
	ClientAliveInterval 60
```

Start the server as that user, with the address that others reach sshd at:

```
tharsis --data /home/git/forge --ssh-url ssh://git@git.example.org --web-url https://git.example.org
```

With another port, that is `ssh://git@git.example.org:2222`. `--web-url` is the address of
the pages, for the pull request links that Git shows after a push.

### Visitor limits

With `--visitor-header`, each address can make 120 requests a minute without an
account (see `--visitor-rate`), and run 8 clones, 2 searches, 2 blames, and 2 archive
downloads at once. Past that, it gets a `429 Too Many Requests` telling why and when to
try again. Accounts have no such limits.

The proxy has to replace this header, or visitors can make up an address. Without
the option, there are no limits.

At most 4 searches, 4 blames, and 8 archive downloads run at once, for everyone
together. To keep visitors from using up the searches, `--search accounts` only lets
accounts search code. `--search none` turns it off.

### Upkeep

- **Backups:** stop the server and copy the `--data` folder, which has everything.
- **Hook:** `hooks` in the `--data` folder protects branches. The server does not start
  if programs cannot run there, such as with a `noexec` mount.
- **Cleanup:** repositories get packed when they need it. Objects that nothing uses
  are removed after 2 to 3 weeks.
- **Deleted repositories:** they stay in `repos/.trash` for 30 days. To bring one
  back, move its folder to `repos/OWNER/`. It is private again, without its issues,
  pull requests, and releases. Files of the latter stay in its `release-files` folder.

Use `--no-cleanup` to turn off the last two.

## Testing

```
dub test
rdmd tests/integration.d
```

The second one also needs curl 7.84 or later, and ssh-keygen.

## License

Tharsis is under the [BSD Zero Clause License](LICENSE) (0BSD).

Notices of the libraries it uses are in [THIRD-PARTY](THIRD-PARTY).
