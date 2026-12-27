/// Checks, servers, and requests for the integration tests.
///
/// Variables are per thread, so that each section has its own.
module harness;

import core.atomic : atomicLoad;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds;
import std.algorithm.searching : canFind;
import std.file : mkdir;
import std.format : format;
import std.process : Pid;
import std.string : indexOf;

/// File that is always empty.
version (Windows)
	enum NULL_FILE = "NUL";
else
	enum NULL_FILE = "/dev/null"; /// Ditto

/// Name to request as without being logged in.
enum VISITOR = "";

/// Time for a command to end.
enum Duration PATIENCE = 60.seconds;

/// Set to end all sections early.
shared bool interrupted;

/// Path of the program being checked.
__gshared string binary;
/// Folder holding everything made here, also the home of git.
__gshared string top;

/// Folder of the section.
string work;
/// Data folder of the last server hosting repositories.
string data;
/// Address of the last server.
string url;

/// What a section found.
struct Results
{
	///
	size_t checks;
	///
	size_t failed;
	/// One message for each failure
	string[] failures;
}

/// Command that was started.
struct Program
{
	/// Command line
	string[] command;
	/// Path of what it outputs
	string output;
	///
	Pid pid;
}

/// Command that ended.
struct Ended
{
	/// Exit code
	int status;
	/// What it wrote to its standard output and error
	string output;
}

private
{
	/// Results of the section so far
	Results results;
	/// Programs that could still be running
	Program[] running;
	/// Number of programs started
	size_t started;
	/// Paths of what the servers wrote
	string[] logs;
/// Process of the last server.
private int server;
}

//
// Sections
//

/// Create the top folder, and keep the configuration of whoever runs this out of it.
void createTop()
{
	import std.algorithm.searching : startsWith;
	import std.file : tempDir, write;
	import std.path : buildPath;
	import std.process : environment;
	import std.uuid : randomUUID;

	foreach (string name; environment.toAA().keys)
	{
		if (name.startsWith("GIT_") || ["SSH_ASKPASS", "XDG_CONFIG_HOME", "http_proxy", "https_proxy", "all_proxy",
			"HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"].canFind(name))
			environment.remove(name);
	}
	top = buildPath(tempDir(), "tharsis-tests-" ~ randomUUID().toString());
	mkdir(top);
	environment["HOME"] = top;
	environment["GIT_CONFIG_NOSYSTEM"] = "1";
	environment["GIT_TERMINAL_PROMPT"] = "0";
	environment["LC_ALL"] = "C";
	// Maintenance runs in the background, past the end of the tests
	write(top ~ "/.gitconfig", "[user]\n\tname = Tester\n\temail = tester@localhost\n" ~
		"[init]\n\tdefaultBranch = master\n[maintenance]\n\tauto = false\n[gc]\n\tauto = 0\n");
}

/// Create the accounts of serveForge. Sections share them, hashing passwords is slow.
void createAccounts()
{
	string folder = top ~ "/data";
	run([binary, "--data", folder, "--admin", "root"], "password1\n");
	serve("--data", folder);
	enforceLogin("root");
	foreach (string user; ["alice", "Bob", "carol"])
	{
		status("root", "-d", "name=" ~ user ~ "&password=password1", url ~ "/users");
		enforceLogin(user);
	}
}

/// Run a section in a folder of its own.
Results runSection(string name, void function() section)
{
	import std.file : readText;
	import std.string : lineSplitter;

	results = Results.init;
	try
	{
		work = top ~ "/" ~ name;
		mkdir(work);
		scope(exit) stopAll();
		section();
		string errors;
		foreach (string log; logs)
		{
			foreach (string line; readText(log).lineSplitter)
			{
				if (line.canFind("ERROR") || line.canFind("CRITICAL"))
					errors ~= line ~ "\n";
			}
		}
		same("errors logged", errors, "");
	}
	// Includes asserts and bad indexes, which only this section should end for
	catch (Throwable ex)
		fail(format("stopped before its end: %s (%s:%d)", ex.msg, ex.file, ex.line));
	return results;
}

//
// Checks
//

/// Count a failure.
private void fail(string message)
{
	results.failed++;
	results.failures ~= message;
}

/// Check a condition.
void check(string name, bool condition, lazy string message)
{
	results.checks++;
	if (condition == false)
		fail(name ~ ": " ~ message);
}

/// Check that actual is as expected.
void same(string name, string actual, string expected)
{
	check(name, actual == expected, format("got '%s', expected '%s'", actual, expected));
}

/// Check that text has part.
void has(string name, string text, string part)
{
	check(name, text.canFind(part), format("lacks '%s'", part));
}

/// Check that text does not have part.
void lacks(string name, string text, string part)
{
	check(name, text.canFind(part) == false, format("has '%s'", part));
}

/// Check that a command succeeds.
void ok(string name, string[] command...)
{
	ok(name, finish(start(command)));
}

/// Check that a command succeeded.
void ok(string name, Ended ended)
{
	check(name, ended.status == 0, ended.output);
}

/// Check that a command fails, and that its output has part.
void refused(string name, string part, string[] command...)
{
	Ended ended = finish(start(command));
	check(name, ended.status != 0, "was accepted");
	has(name, ended.output, part);
}

//
// Programs
//

/// Start a command in the background.
Program start(string[] command, const(void)[] input = null, string[string] variables = null)
{
	import std.file : write;
	import std.process : spawnProcess;
	import std.stdio : File;

	if (atomicLoad(interrupted))
		throw new Exception("interrupted");
	started++;
	Program program = Program(command.dup, format("%s/output-%d", work, started));
	string inputPath = NULL_FILE;
	if (input.length)
	{
		inputPath = format("%s/input-%d", work, started);
		write(inputPath, input);
	}
	File output = File(program.output, "wb");
	program.pid = spawnProcess(command, File(inputPath, "rb"), output, output, variables);
	running ~= program;
	return program;
}

/// Wait for a program to end.
Ended finish(Program program)
{
	import std.file : read, remove;
	import std.process : tryWait;
	import std.typecons : Tuple;

	MonoTime limit = MonoTime.currTime + PATIENCE;
	Tuple!(bool, "terminated", int, "status") state = tryWait(program.pid);
	while (state.terminated == false)
	{
		if (atomicLoad(interrupted))
			throw new Exception("interrupted");
		if (MonoTime.currTime >= limit)
			throw new Exception(format("%-(%s %) takes too long", program.command));
		Thread.sleep(1.msecs);
		state = tryWait(program.pid);
	}
	forget(program);
	Ended ended = Ended(state.status, cast(string)read(program.output));
	remove(program.output);
	return ended;
}

/// Run a command that has to succeed. Its output.
string run(string[] command, const(void)[] input = null)
{
	Ended ended = finish(start(command, input));
	if (ended.status)
		throw new Exception(format("%-(%s %) failed: %s", command, ended.output));
	return ended.output;
}

/// Stop a program.
void stop(Program program)
{
	import std.process : kill, tryWait, wait;

	if (tryWait(program.pid).terminated == false)
	{
		kill(program.pid);
		wait(program.pid);
	}
	forget(program);
}

/// Stop all programs of the section, the last first.
void stopAll()
{
	while (running.length)
		stop(running[$ - 1]);
}

/// Take a program that ended out of those running.
private void forget(Program program)
{
	import std.algorithm.iteration : filter;
	import std.array : array;
	running = running.filter!((Program other) => other.pid !is program.pid).array;
}

/// Wait until condition is true. False if that takes too long.
bool eventually(bool delegate() condition)
{
	MonoTime limit = MonoTime.currTime + PATIENCE;
	while (condition() == false)
	{
		if (MonoTime.currTime >= limit)
			return false;
		Thread.sleep(20.msecs);
	}
	return true;
}

//
// Servers and requests
//

/// Start Tharsis on any free port and set url.
void serve(string[] options...)
{
	import std.array : split;
	import std.file : readText;
	import std.process : tryWait;

	Program program = start([binary, "--port", "0"] ~ options);
	server = program.pid.processID;
	logs ~= program.output;
	string log;
	bool listening = eventually(()
	{
		// Before reading, so that the log is complete
		bool ended = tryWait(program.pid).terminated;
		log = readText(program.output);
		string[] parts = log.split(" port ");
		if (parts.length > 1 && parts[1].canFind('\n'))
		{
			url = "http://127.0.0.1:" ~ parts[1].split("\n")[0];
			return true;
		}
		if (ended)
			throw new Exception("Tharsis did not start: " ~ log);
		return false;
	});
	if (listening == false)
		throw new Exception("Tharsis does not listen: " ~ log);
}

/// Most memory the last server used so far, in MiB.
version (linux) size_t serverMemory()
{
	import std.conv : to;
	import std.file : readText;
	import std.string : strip;
	string status = readText(format("/proc/%d/status", server));
	return between(status, "VmHWM:", "kB")[0].strip.to!size_t / 1024;
}

/// Uploads the last server has open.
version (linux) size_t serverUploads()
{
	import std.file : dirEntries, DirEntry, FileException, readLink, SpanMode;
	size_t count;
	foreach (DirEntry entry; dirEntries(format("/proc/%d/fd", server), SpanMode.shallow))
		try
			count += readLink(entry.name).canFind("/.upload-");
		catch (FileException)
			continue; // Closed meanwhile
	return count;
}

/// What the last server wrote so far.
string serverLog()
{
	import std.file : readText;
	return logs.length ? readText(logs[$ - 1]) : null;
}

/// Host repositories in data, where root is an admin, and alice, Bob, and carol are
/// not. All are logged in.
void serveForge(string[] options...)
{
	import std.file : copy, dirEntries, DirEntry, SpanMode;
	import std.path : baseName;

	data = work ~ "/data";
	copyFolder(top ~ "/data", data);
	foreach (DirEntry cookies; dirEntries(top ~ "/setup", "*.cookies", SpanMode.shallow))
		copy(cookies.name, work ~ "/" ~ baseName(cookies.name));
	serve(["--data", data] ~ options);
}

/// Options of any request as user, or as VISITOR.
string[] curl(string user)
{
	string[] command = ["curl", "-q", "-s", "-A", "tharsis-tests"];
	if (user.length)
		command ~= ["-b", format("%s/%s.cookies", work, user)];
	return command;
}

/// Request something using options of curl. Its content.
string page(string user, string[] options...)
{
	return finish(start(curl(user) ~ options)).output;
}

/// Request something using options of curl. Its status and redirection.
string status(string user, string[] options...)
{
	return statusOf(finish(startStatus(user, options)));
}

/// Start what status does.
Program startStatus(string user, string[] options...)
{
	return start(curl(user) ~ options ~ ["-o", NULL_FILE, "-w", "%{http_code} %{redirect_url}"]);
}

/// Status and redirection out of what startStatus started.
string statusOf(Ended ended)
{
	import std.string : stripRight;
	return ended.output.stripRight(" ");
}

/// Log in and keep the session as user, or session if given. Its status.
string login(string user, string password = "password1", string session = null)
{
	return run(["curl", "-q", "-s", "-A", "tharsis-tests", "-o", NULL_FILE, "-w", "%{http_code}",
		"-c", format("%s/%s.cookies", work, session ? session : user),
		"-d", format("name=%s&password=%s", user, password), url ~ "/login"]);
}

/// Log in where that has to work.
private void enforceLogin(string user)
{
	if (login(user) != "303")
		throw new Exception("Cannot log in as " ~ user);
}

/// Create a repository.
void create(string user, string name, string fields = null)
{
	status(user, "-d", format("name=%s&branch=main&%s", name, fields), url ~ "/new");
}

//
// Git
//

/// Address of a repository for git as user.
string remote(string user, string path, string password = "password1")
{
	import std.array : replace;
	return format("%s/repos/%s", url.replace("://", format("://%s:%s@", user, password)), path);
}

/// Run git in a folder, where it has to succeed. Its output without the last line break.
string git(string folder, string[] arguments...)
{
	import std.string : chomp;
	return run(["git", "-C", folder] ~ arguments).chomp;
}

/// Commit what was added.
void commit(string folder, string message)
{
	git(folder, "commit", "-q", "--allow-empty", "-m", message);
}

/// Make a repository to push from, with one commit. Its path.
string makeLocal()
{
	import std.file : write;
	string folder = work ~ "/local";
	run(["git", "init", "-q", folder]);
	write(folder ~ "/file", "hello\n");
	git(folder, "add", ".");
	commit(folder, "Local change");
	return folder;
}

//
// Text and files
//

/// All parts of text that are between start and the next end.
string[] between(string text, string start, string end)
{
	string[] parts;
	for (ptrdiff_t at = text.indexOf(start); at >= 0; at = text.indexOf(start))
	{
		text = text[at + start.length .. $];
		ptrdiff_t length = text.indexOf(end);
		if (length < 0)
			break;
		parts ~= text[0 .. length];
	}
	return parts;
}

/// Sorted names in a folder, without hidden ones.
string list(string folder)
{
	import std.algorithm.sorting : sort;
	import std.array : join;
	import std.file : dirEntries, DirEntry, SpanMode;
	import std.path : baseName;

	string[] names;
	foreach (DirEntry entry; dirEntries(folder, SpanMode.shallow))
	{
		string name = baseName(entry.name);
		if (name[0] != '.')
			names ~= name;
	}
	return names.sort.join(" ");
}

/// Copy a folder with all it has.
void copyFolder(string from, string to)
{
	import std.file : copy, dirEntries, DirEntry, SpanMode;
	import std.path : baseName;

	mkdir(to);
	foreach (DirEntry entry; dirEntries(from, SpanMode.shallow))
	{
		string target = to ~ "/" ~ baseName(entry.name);
		if (entry.isDir)
			copyFolder(entry.name, target);
		else
			copy(entry.name, target);
	}
}

/// Remove a folder with all it has.
void removeFolder(string path)
{
	import std.file : dirEntries, DirEntry, FileException, rmdirRecurse, setAttributes, SpanMode;

	// Commands that were stopped could still have others writing there
	foreach (size_t attempt; 0 .. 50)
	{
		try
		{
			// Files of git are read-only, which Windows does not remove
			version (Windows)
			{
				import core.sys.windows.windows : FILE_ATTRIBUTE_NORMAL;
				foreach (DirEntry entry; dirEntries(path, SpanMode.depth))
				{
					if (entry.isFile)
						setAttributes(entry.name, FILE_ATTRIBUTE_NORMAL);
				}
			}
			rmdirRecurse(path);
			return;
		}
		catch (FileException)
			Thread.sleep(100.msecs);
	}
	rmdirRecurse(path);
}
