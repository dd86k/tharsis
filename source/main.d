/// Command line entry point.
module main;

import core.thread : Thread;
import core.time : hours;
import std.algorithm.comparison : min;
import std.conv : ConvException, text, to;
import std.file : mkdirRecurse;
import std.getopt : defaultGetoptPrinter, getopt, GetoptResult;
import std.parallelism : totalCPUs;
import std.path : buildPath;
import std.stdio : stderr;
import std.typecons : Nullable;
import tharsis.accounts : Account, AccountName, AccountStore;
import tharsis.database : Storage;
import tharsis.limits : LimitRules, SearchAccess, VISITOR_RATE;
import tharsis.password : Password;
import tharsis.site : createServer;
import tharsis.ssh;
import tharsis.store : RepositoryStore;
import tharsis.web : WebUrl;
import ddhttpd;
import ddlogger;

/// Parse the command line and serve until killed. Exit code.
int main(string[] args)
{
	string host = "127.0.0.1";
	ushort port = 8080;
	string data;
	string browse;
	string admin;
	uint maxPush = 1024;
	uint maxUpload = 1024;
	bool noCleanup;
	string sshText;
	Nullable!SshUrl sshUrl;
	string webText;
	Nullable!WebUrl webUrl;
	string sshKey;
	long sshSession;
	LimitRules rules;
	string searchText = "all";

	GetoptResult opts;
	try
	{
		opts = getopt(args,
			"host", "Address to listen on (default: 127.0.0.1)", &host,
			"p|port", "Port to listen on (default: 8080)", &port,
			"data", "Host repositories, keeping them and the accounts in this folder, created if missing", &data,
			"admin", "Create this admin account, or set its password if it exists, then exit. Needs --data", &admin,
			"browse", "Only browse the Git repositories in this folder, open to all visitors", &browse,
			"max-push", "Biggest push accepted, in MiB (default: 1024)", &maxPush,
			"max-upload", "Most to upload to a release at once, in MiB (default: 1024)", &maxUpload,
			"visitor-header", "Limit visitors without an account, by the address in this header, which the proxy "~
				"in front always has to set, such as X-Real-IP", &rules.header,
			"visitor-rate", text("Pages and Git requests for each of them in a minute (default: ", VISITOR_RATE, ")"),
				&rules.rate,
			"search", "Who can search code: all, accounts, or none (default: all)", &searchText,
			"ssh-url", "Let accounts use SSH, with sshd set up as in the README and reached at this address, "~
				"such as ssh://git@example.org", &sshText,
			"web-url", "Address of the pages, such as https://git.example.org, for links shown after pushing over SSH. "~
				"Needs --ssh-url", &webText,
			"ssh-key", "Used by sshd to look up a key. Needs --data", &sshKey,
			"ssh-session", "Used by sshd to run Git for the key of this ID. Needs --data", &sshSession,
			"no-cleanup", "Never pack repositories, remove their unused objects, or empty the trash", &noCleanup);
		if (opts.helpWanted)
		{
			defaultGetoptPrinter("Usage: tharsis (--data DIR | --browse DIR) [options]", opts.options);
			return 0;
		}
		if (maxPush == 0)
			throw new Exception("--max-push needs at least 1");
		if (maxUpload == 0)
			throw new Exception("--max-upload needs at least 1");
		if (rules.rate == 0)
			throw new Exception("--visitor-rate needs at least 1");
		if (rules.rate != VISITOR_RATE && rules.header.length == 0)
			throw new Exception("--visitor-rate needs --visitor-header NAME");
		if (rules.header && rules.header.length == 0)
			throw new Exception("--visitor-header needs the name of a header");
		try
			rules.search = searchText.to!SearchAccess;
		catch (ConvException)
			throw new Exception("--search needs all, accounts, or none");
		if (rules.search == SearchAccess.accounts && browse.length)
			throw new Exception("--search accounts needs --data, as --browse has no accounts");
		if (data.length && browse.length)
			throw new Exception("--data and --browse cannot be used together");
		if (admin && data.length == 0)
			throw new Exception("--admin needs --data DIR");
		if ((sshText || sshKey || sshSession) && data.length == 0)
			throw new Exception("SSH needs --data DIR");
		version (Windows)
			if (sshText || sshKey || sshSession)
				throw new Exception("SSH does not work on Windows");
		if (sshText)
		{
			sshUrl = SshUrl.parse(sshText);
			if (sshUrl.isNull)
				throw new Exception("--ssh-url needs an address like ssh://git@example.org:2222");
		}
		if (webText)
		{
			if (sshText is null)
				throw new Exception("--web-url needs --ssh-url");
			webUrl = WebUrl.parse(webText);
			if (webUrl.isNull)
				throw new Exception("--web-url needs an address like https://git.example.org");
		}
		// Empty ones, such as from unset shell variables, would be the current folder
		if (data.length == 0 && browse.length == 0)
			throw new Exception("Needs --data DIR to host repositories, or --browse DIR to only look at some");
	}
	catch (Exception ex)
	{
		stderr.writeln("error: ", ex.msg);
		return 1;
	}

	version (Posix)
		if (sshKey || sshSession)
			try
				return sshKey ? printKey(data, sshKey) :
					runSession(data, RepositoryStore.open(buildPath(data, "repos")), sshSession);
			catch (Exception ex)
			{
				stderr.writeln("error: ", ex.msg);
				return 1;
			}

	logAddAppender(new ConsoleAppender());
	logSetLevels(logUpTo(LogLevel.info));

	RepositoryStore store;
	Storage storage;
	AccountStore accounts;
	try
	{
		if (data.length)
		{
			createPrivate(data);
			storage = new Storage(buildPath(data, "accounts.db"));
			accounts = new AccountStore(storage);
		}
		if (admin)
		{
			scope(exit) storage.close();
			return setAdmin(accounts, admin);
		}
		if (data.length)
		{
			string folder = buildPath(data, "repos");
			mkdirRecurse(folder);
			store = RepositoryStore.open(folder);
			store.cleanUp();
		}
		else
			store = RepositoryStore.open(browse);
	}
	catch (Exception ex)
	{
		logCritical("%s", ex.msg);
		return 1;
	}

	if (accounts && accounts.hasAdmin() == false)
		logWarning("There is no admin account yet, add one using --admin NAME");
	if (accounts && host != "127.0.0.1" && host != "::1" && host != "localhost")
		logWarning("Passwords are sent unencrypted unless a proxy in front does HTTPS");

	// Pages wait on git, so one thread would hold up everyone
	size_t pushLimit = cast(size_t)min(cast(ulong)maxPush << 20, size_t.max);
	size_t uploadLimit = cast(size_t)min(cast(ulong)maxUpload << 20, size_t.max);
	HTTPServer server;
	try
		server = createServer(store, storage, accounts, pushLimit, uploadLimit, noCleanup == false, rules, sshUrl,
			webUrl, data)
			.threadPoolSize(min(totalCPUs, 8));
	catch (Exception ex)
	{
		logCritical("%s", ex.msg);
		return 1;
	}
	try
		server.start(host, port);
	catch (Exception ex)
	{
		logCritical("Cannot listen on %s port %d: %s", host, port, ex.msg);
		return 1;
	}
	logInfo("Listening on %s port %d", host, server.port);

	// The server runs on its own thread
	while (true)
		Thread.sleep(1.hours);
}

/// Create the folder at path if missing, closed to other users of the system.
void createPrivate(string path)
{
	import std.file : exists;
	if (exists(path))
		return;
	mkdirRecurse(path);
	version (Posix)
	{
		import std.conv : octal;
		import std.file : setAttributes;
		setAttributes(path, octal!700);
	}
}

/// Create an admin account, or give an existing one a new password. Exit code.
int setAdmin(AccountStore accounts, string text)
{
	import std.stdio : writeln;

	Nullable!AccountName name = AccountName.parse(text);
	if (name.isNull)
		throw new Exception("Names have up to 40 letters, digits, dots, dashes, and underscores");
	Nullable!Password password = Password.parse(askPassword("Password for " ~ text ~ ": "));
	if (password.isNull)
		throw new Exception("Passwords need at least 8 characters");

	Nullable!Account created = accounts.create(name.get, password.get, true);
	if (created.isNull)
	{
		Account existing = accounts.find(name.get).get;
		accounts.setPassword(existing.id, password.get);
		accounts.update(existing.id, true, true);
		writeln("Updated ", existing.name);
	}
	else
		writeln("Created ", created.get.name);
	return 0;
}

/// Line typed by the user, hidden on terminals.
string askPassword(string prompt)
{
	import std.stdio : stdin, write, writeln;
	import std.string : chomp;

	version (Posix)
	{
		import core.sys.posix.termios : ECHO, tcgetattr, TCSAFLUSH, tcsetattr, termios;
		termios before;
		bool terminal = tcgetattr(stdin.fileno, &before) == 0;
		if (terminal)
		{
			termios hidden = before;
			hidden.c_lflag &= ~ECHO;
			tcsetattr(stdin.fileno, TCSAFLUSH, &hidden);
		}
		scope(exit)
			if (terminal)
			{
				tcsetattr(stdin.fileno, TCSAFLUSH, &before);
				writeln();
			}
	}
	else version (Windows)
	{
		import core.sys.windows.windows : DWORD, ENABLE_ECHO_INPUT, GetConsoleMode, SetConsoleMode;
		DWORD before;
		bool terminal = GetConsoleMode(stdin.windowsHandle, &before) != 0;
		if (terminal)
			SetConsoleMode(stdin.windowsHandle, before & ~ENABLE_ECHO_INPUT);
		scope(exit)
			if (terminal)
			{
				SetConsoleMode(stdin.windowsHandle, before);
				writeln();
			}
	}
	if (terminal)
	{
		import std.stdio : stdout;
		write(prompt);
		stdout.flush();
	}
	return stdin.readln().chomp;
}
