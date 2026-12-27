/// Copying repositories in the background, as big ones take minutes.
module tharsis.copies;

import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : Duration, MonoTime;
import ddlogger;

/// Thrown when asking for a repository that is still being copied.
class CopyRunning : Exception
{
	/// Name of the new repository.
	string name;

	///
	this(string name, string file = __FILE__, size_t line = __LINE__)
	{
		super("This repository is still being copied", file, line);
		this.name = name;
	}
}

/// What is known about a copy, by the name of the new repository.
enum CopyState
{
	/// Never started, or done.
	none,
	running,
	failed,
}

/// Copies being made, each on a thread of its own.
final class Copies
{
	///
	this()
	{
		mutex = new Mutex();
		ended = new Condition(mutex);
	}

	/// Run work, which makes the repository called name. False if too many run.
	bool start(string name, void delegate() work)
	{
		synchronized (mutex)
		{
			if (running >= RUNNING_MAX)
				return false;
			running++;
			states[name] = CopyState.running;
		}
		void run()
		{
			CopyState state = CopyState.failed;
			try
			{
				work();
				state = CopyState.none;
			}
			catch (Exception ex)
				logWarning("Cannot copy to %s: %s", name, ex.msg);
			end(name, state);
		}
		scope(failure) end(name, CopyState.none);
		Thread thread = new Thread(&run);
		thread.isDaemon = true;
		thread.start();
		return true;
	}

	/// Wait for a copy to end, but no longer than patience.
	void wait(string name, Duration patience)
	{
		MonoTime limit = MonoTime.currTime + patience;
		synchronized (mutex)
			while (states.get(name, CopyState.none) == CopyState.running)
			{
				Duration left = limit - MonoTime.currTime;
				if (left <= Duration.zero)
					return;
				ended.wait(left);
			}
	}

	/// State of a copy.
	CopyState state(string name)
	{
		synchronized (mutex)
			return states.get(name, CopyState.none);
	}

	/// Stop telling that a copy failed.
	void dismiss(string name)
	{
		synchronized (mutex)
			if (states.get(name, CopyState.none) == CopyState.failed)
				states.remove(name);
	}

private:
	/// Most copies made at once
	enum RUNNING_MAX = 4;

	Mutex mutex;
	/// Told when a copy ended
	Condition ended;
	/// Copies that run or failed
	CopyState[string] states;
	size_t running;

	/// Take a copy as ended.
	void end(string name, CopyState state)
	{
		synchronized (mutex)
		{
			running--;
			if (state == CopyState.none)
				states.remove(name);
			else
				states[name] = state;
			ended.notifyAll();
		}
	}
}
unittest
{
	import core.sync.semaphore : Semaphore;
	import core.time : msecs, seconds;

	Copies copies = new Copies();
	Semaphore go = new Semaphore();
	string[] names = ["a", "b", "c", "d"];
	foreach (string name; names)
		assert(copies.start(name, () => go.wait()));
	assert(copies.start("e", () {}) == false);
	assert(copies.state("e") == CopyState.none);
	copies.wait("a", 1.msecs);
	assert(copies.state("a") == CopyState.running);
	copies.dismiss("a");
	assert(copies.state("a") == CopyState.running);
	foreach (string name; names)
		go.notify();
	foreach (string name; names)
	{
		copies.wait(name, 10.seconds);
		assert(copies.state(name) == CopyState.none);
	}

	assert(copies.start("a", () { throw new Exception("Expected by a test"); }));
	copies.wait("a", 10.seconds);
	assert(copies.state("a") == CopyState.failed);
	copies.dismiss("a");
	assert(copies.state("a") == CopyState.none);
	assert(copies.running == 0 && copies.states.length == 0);
}
