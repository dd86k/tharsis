/// Cloning, fetching, and pushing over SSH, with OpenSSH in front.
///
/// sshd runs this program twice for a client: to find its key, then as the only command
/// that key allows. Both ask the server through a socket in the data folder, because the
/// locks are in its process.
/// NOTE: Git inherits the connection of a session. The server takes its end as that of git,
///       which can go on for a while without its client.
module tharsis.ssh;

import std.typecons : Nullable, nullable;
import tharsis.git : cut, Guard, Repository, Service, WireProtocol;
import tharsis.transport : parseProtocol, parseService;

/// Address that users reach sshd at, like "ssh://git@example.org:2222".
struct SshUrl
{
	private string base;

	/// Address from text, or null if it is not one with a user and a host.
	static Nullable!SshUrl parse(string text)
	{
		import std.algorithm.searching : canFind, count, endsWith, startsWith;
		import std.ascii : isAlphaNum;
		enum SCHEME = "ssh://";
		if (text.startsWith(SCHEME) == false)
			return Nullable!SshUrl();
		string host = text[SCHEME.length .. $];
		if (host.endsWith("/"))
			host = host[0 .. $ - 1];
		string base = SCHEME ~ host;
		// These end up in commands to paste
		foreach (char c; host)
			if (isAlphaNum(c) == false && "-._:[]@".canFind(c) == false)
				return Nullable!SshUrl();
		if (host.count('@') != 1)
			return Nullable!SshUrl();
		string user = cut(host, '@');
		foreach (string part; [user, host])
			if (part.length == 0 || part[0] == '-' || part[0] == ':')
				return Nullable!SshUrl();
		return nullable(SshUrl(base));
	}

	/// Clone URL of a repository.
	string of(ref const Repository repo) const
	{
		import tharsis.html : encodeUrl;
		return base ~ "/" ~ encodeUrl(repo.name);
	}
}
unittest
{
	Repository repo = Repository("alice/tools", null);
	assert(SshUrl.parse("ssh://git@example.org").get.of(repo) == "ssh://git@example.org/alice/tools");
	assert(SshUrl.parse("ssh://git@[::1]:2222/").get.of(repo) == "ssh://git@[::1]:2222/alice/tools");
	foreach (string bad; [null, "", "git@example.org", "https://git@a", "ssh://", "ssh://a", "ssh://@a", "ssh://git@",
		"ssh://git@-a", "ssh://-a@b", "ssh://git@:22", "ssh://a@b@c", "ssh://git@a/b", "ssh://git@a b",
		"ssh://git@a;b"])
		assert(SshUrl.parse(bad).isNull, bad);
}

/// What git asks the other end of SSH to run.
struct SshCommand
{
	///
	Service service;
	/// Name of the repository as typed, like "alice/tools".
	string path;

	/// Command from text like "git-upload-pack '/alice/tools'", or null if it is another.
	static Nullable!SshCommand parse(string text)
	{
		import std.algorithm.searching : canFind, startsWith;
		import std.ascii : isControl;
		string path = text;
		string program = cut(path, ' ');
		if (program == "git")
			program ~= "-" ~ cut(path, ' ');
		Nullable!Service service = parseService(program);
		if (service.isNull || path.length < 2 || path[0] != '\'' || path[$ - 1] != '\'')
			return Nullable!SshCommand();
		path = path[1 .. $ - 1];
		if (path.startsWith("/"))
			path = path[1 .. $];
		foreach (char c; path)
			if (isControl(c) || c == '\'')
				return Nullable!SshCommand();
		return path.length ? nullable(SshCommand(service.get, path)) : Nullable!SshCommand();
	}
}
unittest
{
	assert(SshCommand.parse("git-upload-pack '/alice/tools'").get == SshCommand(Service.fetch, "alice/tools"));
	assert(SshCommand.parse("git receive-pack 'a b'").get == SshCommand(Service.push, "a b"));
	foreach (string bad; [null, "", "sh", "git", "git-upload-pack", "git-upload-pack ", "git-upload-pack '",
		"git-upload-pack ''", "git-upload-pack '/'", "git-upload-pack a", "git-upload-archive 'a'", "git gc 'a'",
		"git-upload-pack 'a'; id", "git-upload-pack 'a' 'b'", "git-upload-pack 'a\nb'"])
		assert(SshCommand.parse(bad).isNull, bad);
}

version (Posix):

import core.atomic : atomicOp;
import core.thread : Thread;
import core.time : Duration, hours, msecs, seconds;
import std.conv : text, to;
import std.socket : AddressFamily, Socket, SocketException, SocketOption, SocketOptionLevel, SocketType, UnixAddress;
import ddlogger;
import tharsis.accounts : Access, Account, AccountStore;
import tharsis.finder : RepositoryFinder;
import tharsis.locks : Hold, RepositoryBusy, RepositoryLocks, Use;
import tharsis.protection : hooksPath;
import tharsis.pushes : Push, Pushes;
import tharsis.ssh_key : SshKey;
import tharsis.store : RepositoryStore;
import tharsis.web : Viewer;

/// Answers the programs that sshd runs. Each request is a line:
///
/// "key BASE64" gets the ID of that key, or an empty line.
/// "session ID SERVICE PATH" gets "ok LIMIT USER GUARD NAME" or "no REASON", where GUARD
/// is empty besides for pushes. After a push, a line with anything gets lines to show to the user.
final class SshServer
{
	/// Listen in the data folder. Pushes have up to pushLimit bytes. Links to pages start
	/// with site, and are left out if it is null.
	this(string data, AccountStore accounts, RepositoryFinder finder, RepositoryLocks locks, Pushes pushes,
		size_t pushLimit, string site)
	{
		import std.conv : octal;
		import std.file : exists, remove, setAttributes;

		this.accounts = accounts;
		this.finder = finder;
		this.locks = locks;
		this.pushes = pushes;
		this.pushLimit = pushLimit;
		this.site = site;

		string path = socketPath(data);
		if (exists(path))
		{
			if (isAnswered(path))
				throw new Exception("Another server is using " ~ data);
			remove(path);
		}
		listener = new Socket(AddressFamily.UNIX, SocketType.STREAM);
		try
			listener.bind(new UnixAddress(path));
		catch (SocketException ex)
			throw new Exception(text("Cannot create ", path, ": ", ex.msg));
		// Nobody can connect before it listens
		setAttributes(path, octal!600);
		listener.listen(64);
		Thread thread = new Thread(&run);
		thread.isDaemon = true;
		thread.start();
	}

private:
	/// Most sessions at once.
	enum int SESSIONS_MAX = 32;

	/// Session that was allowed.
	static struct Grant
	{
		/// Name of the account
		string user;
		/// Full name
		string repository;
	}

	AccountStore accounts;
	RepositoryFinder finder;
	RepositoryLocks locks;
	Pushes pushes;
	size_t pushLimit;
	/// Null if unknown
	string site;
	Socket listener;
	/// Sessions so far
	shared int sessions;

	/// Answer connections forever.
	void run()
	{
		while (true)
			try
				serve(listener.accept());
			catch (Exception ex)
			{
				logWarning("Cannot answer sshd: %s", ex.msg);
				Thread.sleep(100.msecs); // Can be out of files for a while
			}
	}

	/// Answer a connection on a thread of its own.
	void serve(Socket peer)
	{
		void work()
		{
			scope(exit) peer.close();
			try
				answer(peer);
			catch (Exception ex)
				logWarning("SSH request failed: %s", ex.msg);
		}
		scope(failure) peer.close();
		Thread thread = new Thread(&work);
		thread.isDaemon = true;
		thread.start();
	}

	/// Answer the request of peer, until its session is over.
	void answer(Socket peer)
	{
		peer.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 10.seconds);
		string request = readLine(peer);
		switch (cut(request, ' '))
		{
		case "key":
			Nullable!SshKey key = SshKey.parseBlob(request);
			Nullable!long id = key.isNull ? Nullable!long() : accounts.findKey(key.get);
			writeLine(peer, id.isNull ? "" : id.get.to!string);
			break;
		case "session":
			long id = cut(request, ' ').to!long;
			Nullable!Service service = parseService("git-" ~ cut(request, ' '));
			if (service.isNull)
				throw new Exception("Bad service");
			serveSession(peer, id, service.get, request);
			break;
		default:
			// Also from isAnswered
		}
	}

	/// Let the owner of a key use the repository at path, or tell peer why not.
	void serveSession(Socket peer, long key, Service service, string path)
	{
		scope(exit) atomicOp!"-="(sessions, 1);
		if (atomicOp!"+="(sessions, 1) > SESSIONS_MAX)
		{
			writeLine(peer, "no The server is busy, try again in a moment");
			return;
		}
		Grant grant;
		string reason = authorize(key, service, path, grant);
		Hold hold;
		scope(exit)
			if (hold)
				hold.release();
		if (reason is null && service == Service.push)
			try
			{
				hold = locks.take(Use.share, grant.repository);
				// It could be gone, or not theirs to push to, after waiting
				reason = authorize(key, service, path, grant);
			}
			catch (RepositoryBusy ex)
				reason = ex.msg;
		if (reason)
		{
			writeLine(peer, "no " ~ reason);
			return;
		}
		Push push;
		if (service == Service.push)
		{
			logInfo("%s pushes to %s over SSH", grant.user, grant.repository);
			push = pushes.begin(finder.byName(grant.repository).get, grant.user, site);
		}
		writeLine(peer, text("ok ", pushLimit, " ", grant.user, " ", push ? push.guard.toString() : null, " ",
			grant.repository));
		bool asked = waitForEnd(peer);
		if (push is null)
			return;
		string[] lines = push.finish();
		hold.release();
		if (asked)
			foreach (string line; lines)
				writeLine(peer, line);
	}

	/// Look up who has a key, and the repository at path. Why they cannot use service
	/// on it, or null if they can.
	string authorize(long key, Service service, string path, out Grant grant)
	{
		Nullable!Account account = accounts.keyOwner(key);
		if (account.isNull)
			return "This key was removed";
		Viewer viewer = Viewer(true, account);
		Nullable!Repository repo = finder.byName(path);
		if (repo.isNull || finder.canRead(viewer, repo.get.name) == false)
			return "Repository not found";
		if (service == Service.push && accounts.access(account, repo.get.name) < Access.write)
			return "You can read this repository, but not push to it";
		grant = Grant(account.get.name, repo.get.name);
		return null;
	}
}

/// Print the authorized_keys line for the key a client has, or nothing if it is unknown.
/// Exit code.
int printKey(string data, string base64)
{
	import std.array : replace;
	import std.file : thisExePath;
	import std.path : absolutePath, buildNormalizedPath;
	import std.process : escapeShellCommand;
	import std.stdio : writefln;

	Nullable!SshKey key = SshKey.parseBlob(base64);
	if (key.isNull)
		return 0;
	string id = ask(data, "key " ~ key.get.base64);
	if (id.length == 0)
		return 0;
	string command = escapeShellCommand(thisExePath(), "--data", buildNormalizedPath(absolutePath(data)),
		"--ssh-session", id);
	writefln(`restrict,command="%s" %s %s`, command.replace(`"`, `\"`), key.get.type, key.get.base64);
	return 0;
}

/// Run what the client of sshd asks for as the owner of a key. store has the
/// repositories in the data folder. Exit code.
int runSession(string data, RepositoryStore store, long key)
{
	import core.sync.semaphore : Semaphore;
	import std.algorithm.searching : startsWith;
	import std.process : environment, kill, Pid, wait;
	import std.stdio : stderr;

	/// Time for a session to end, as it keeps others from renaming or deleting.
	enum Duration PATIENCE = 6.hours;

	string typed = environment.get("SSH_ORIGINAL_COMMAND");
	if (typed.length == 0)
	{
		stderr.writeln("Your key works. There is no shell here, only Git can use this address.");
		return 1;
	}
	Nullable!SshCommand command = SshCommand.parse(typed);
	if (command.isNull)
	{
		stderr.writeln("error: Only git clone, fetch, and push work here");
		return 1;
	}

	Socket server = connect(data);
	writeLine(server, text("session ", key, " ", cast(string)command.get.service, " ", command.get.path));
	string answer = readLine(server);
	if (cut(answer, ' ') != "ok")
	{
		stderr.writeln("error: ", answer.length ? answer : "The server failed");
		return 1;
	}
	size_t limit = cut(answer, ' ').to!size_t;
	string user = cut(answer, ' ');
	string refs = cut(answer, ' ');
	string folder = answer;
	Account owner = Account(0, cut(folder, '/'));
	Nullable!Repository repo = store.ownedBy(owner).find(folder);
	if (repo.isNull)
		throw new Exception("Repository not found");

	Nullable!Guard guard = Guard.parse(hooksPath(data), refs);
	if (guard.isNull && command.get.service == Service.push)
		throw new Exception("The server failed");
	Pid pid = repo.get.answer(command.get.service, parseProtocol(environment.get("GIT_PROTOCOL")), user, limit,
		guard.get(Guard()));
	Semaphore over = new Semaphore();
	Thread watch = new Thread({ if (over.wait(PATIENCE) == false) kill(pid); });
	watch.start();
	int status;
	{
		// NOTE: Has to be gone before the end, exiting next to a sleeping thread can crash
		scope(exit)
		{
			over.notify();
			watch.join();
		}
		status = wait(pid);
	}
	if (command.get.service == Service.push)
		try
		{
			writeLine(server, "over");
			// Like git shows those of HTTP
			foreach (string line; readLines(server))
				stderr.writeln("remote: ", line);
		}
		catch (Exception) {} // The push itself is done
	return status ? 1 : 0;
}

private:

/// Path of the socket in the data folder.
string socketPath(string data)
{
	import std.path : buildPath;
	return buildPath(data, "ssh.sock");
}

/// True if a server listens at path.
bool isAnswered(string path)
{
	Socket socket = new Socket(AddressFamily.UNIX, SocketType.STREAM);
	scope(exit) socket.close();
	try
		socket.connect(new UnixAddress(path));
	catch (SocketException)
		return false;
	return true;
}

/// Connection to the server using the data folder.
Socket connect(string data)
{
	Socket socket = new Socket(AddressFamily.UNIX, SocketType.STREAM);
	scope(failure) socket.close();
	try
		socket.connect(new UnixAddress(socketPath(data)));
	catch (SocketException ex)
		throw new Exception("The server is not running, or lacks --ssh-url");
	return socket;
}

/// Answer of the server to a request.
string ask(string data, string request)
{
	Socket server = connect(data);
	scope(exit) server.close();
	writeLine(server, request);
	return readLine(server);
}

/// Receive up to buffer.length bytes, trying again when a signal interrupts. 0 at the end.
size_t receive(Socket socket, ubyte[] buffer)
{
	import core.stdc.errno : EINTR, errno;
	while (true)
	{
		ptrdiff_t count = socket.receive(buffer);
		if (count >= 0)
			return count;
		// The garbage collector sends some
		if (errno != EINTR)
			throw new SocketException("Cannot receive: " ~ socket.getErrorText());
	}
}

/// Line without its end. Empty if the other side left, or if it is too long.
string readLine(Socket socket)
{
	import std.string : indexOf;
	/// Fits the longest key, or many protected branches.
	enum size_t LENGTH_MAX = 64 * 1024;
	string line;
	ubyte[] buffer = new ubyte[](1024);
	while (line.length < LENGTH_MAX)
	{
		size_t count = receive(socket, buffer);
		if (count == 0)
			break;
		line ~= cast(const(char)[])buffer[0 .. count];
		ptrdiff_t end = line.indexOf('\n');
		if (end >= 0)
			return line[0 .. end];
	}
	return null;
}

/// Send a line.
void writeLine(Socket socket, string line)
{
	import std.string : representation;
	const(ubyte)[] rest = (line ~ "\n").representation;
	while (rest.length)
	{
		ptrdiff_t count = socket.send(rest);
		if (count <= 0)
			throw new SocketException("Cannot send: " ~ socket.getErrorText());
		rest = rest[count .. $];
	}
}

/// Wait until all processes having the other end are gone, or for one to send something.
/// True for the latter.
bool waitForEnd(Socket socket)
{
	socket.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, Duration.zero);
	ubyte[] buffer = new ubyte[](64);
	return receive(socket, buffer) != 0;
}

/// All lines until the other side leaves.
string[] readLines(Socket socket)
{
	string received;
	ubyte[] buffer = new ubyte[](1024);
	size_t count;
	while ((count = receive(socket, buffer)) != 0)
		received ~= cast(const(char)[])buffer[0 .. count];
	string[] lines;
	while (received.length)
		lines ~= cut(received, '\n');
	return lines;
}
