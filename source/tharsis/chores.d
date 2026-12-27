/// Commands running in the background, which others can stop.
module tharsis.chores;

import core.sync.mutex : Mutex;
import std.process : Config, kill, Pid, spawnProcess, wait;
import std.stdio : File;

/// Thrown when a chore was stopped.
class ChoreStopped : Exception
{
	///
	this(string file = __FILE__, size_t line = __LINE__)
	{
		super("Stopped", file, line);
	}
}

/// Commands run one after the other, until stopped.
final class Chore
{
	///
	this()
	{
		mutex = new Mutex();
	}

	/// Run a command reading input. Its output. Variables are added to the current ones.
	/// Throws ChoreStopped if stopped before it ended, or an Exception with its errors if
	/// it failed. No process is left in either case.
	string run(string[] command, string[string] variables, File input)
	{
		import std.format : format;
		import std.process : pipe, Pipe;
		import std.string : strip;

		/// Most of the errors to keep.
		enum size_t ERRORS_MAX = 1000;

		Config config = Config.none;
		version (Posix)
			config.preExecFunction = &stepBack;
		// To read what it wrote
		config.flags |= Config.Flags.retainStdout;
		Pipe errors = pipe();
		File output = File.tmpfile();
		Pid pid;
		synchronized (mutex)
		{
			if (stopped)
				throw new ChoreStopped();
			pid = spawnProcess(command, input, output, errors.writeEnd, variables, config);
			running = pid;
		}

		// Its own processes have this open too, so the end means that all are gone
		string text;
		foreach (ubyte[] chunk; errors.readEnd.byChunk(4096))
			if (text.length < ERRORS_MAX)
				text ~= cast(const(char)[])chunk;
		// Not after waiting, when the number can be of another process
		synchronized (mutex)
			running = null;
		int status = wait(pid);
		if (isStopped)
			throw new ChoreStopped();
		if (status)
			throw new Exception(format("%s failed with status %d: %s", command[0], status,
				text[0 .. text.length < ERRORS_MAX ? $ : ERRORS_MAX].strip));
		output.rewind();
		string result;
		foreach (ubyte[] chunk; output.byChunk(64 * 1024))
			result ~= cast(const(char)[])chunk;
		return result;
	}

	/// End the current command, and let no other start. Does not wait for that.
	void stop()
	{
		synchronized (mutex)
		{
			if (stopped)
				return;
			stopped = true;
			if (running is null)
				return;
			// With those it started. NOTE: Windows leaves these running
			version (Posix)
			{
				import core.sys.posix.signal : posixKill = kill, SIGTERM;
				posixKill(-running.processID, SIGTERM);
			}
			else
				kill(running);
		}
	}

	/// True once stopped.
	bool isStopped()
	{
		synchronized (mutex)
			return stopped;
	}

private:
	Mutex mutex;
	/// Process of the current command, if any
	Pid running;
	bool stopped;
}

/// Prepare a new process for its command: let others go first, be a group to stop at
/// once, and end along with the server, which the group would keep it from.
version (Posix) private bool stepBack() nothrow @nogc @trusted
{
	import core.sys.posix.unistd : nice, setpgid;
	version (linux)
	{
		import core.sys.linux.sys.prctl : PR_SET_PDEATHSIG, prctl;
		import core.sys.posix.signal : SIGTERM;
		prctl(PR_SET_PDEATHSIG, SIGTERM, 0, 0, 0);
	}
	nice(10);
	return setpgid(0, 0) == 0;
}

version (Posix) unittest
{
	import core.thread : Thread;
	import core.time : msecs, MonoTime, seconds;
	import std.algorithm.searching : canFind;
	import std.array : replicate;
	import std.exception : assertThrown, collectExceptionMsg;

	Chore chore = new Chore();
	string run(string script, string text = null)
	{
		File input = File.tmpfile();
		input.write(text);
		input.rewind();
		return chore.run(["sh", "-c", script], ["A": "b"], input);
	}
	assert(run(`echo "$A"; cat`, "in\nput") == "b\nin\nput" && run("true") is null);
	assert(run("cat", "long".replicate(100_000)).length == 400_000);
	assert(collectExceptionMsg(run("echo Why >&2; exit 3")).canFind("status 3: Why"));
	assert(collectExceptionMsg(run("yes | head -c 200000 >&2; exit 1")).length < 2000);

	// Would take a minute if any of them was left to finish
	MonoTime start = MonoTime.currTime;
	Thread thread = new Thread({ Thread.sleep(50.msecs); chore.stop(); chore.stop(); });
	thread.start();
	assertThrown!ChoreStopped(run("sleep 60 & sleep 60; true"));
	assertThrown!ChoreStopped(run("sleep 60"));
	assert(chore.isStopped && MonoTime.currTime - start < 30.seconds);
	thread.join();
}
