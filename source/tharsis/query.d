/// Git commands that take a while, run while the server does other things.
module tharsis.query;

import core.atomic : atomicLoad, atomicOp;
import core.time : MonoTime, seconds;
import std.array : Appender;
import ddhttpd : STREAM_WAIT;
import ddlogger;
import tharsis.git : GitException;
import tharsis.stream : ProcessStream;

/// Longest a query can wait for its turn, and then run.
enum QUERY_SECONDS = 10;

/// How a query ended.
enum Ending
{
	complete,
	/// There was too much output.
	full,
	/// Out of time.
	late,
	/// Never had its turn.
	busy,
	failed,
}

/// Limit on queries of a kind running at once.
struct Turns
{
	/// Most of them.
	immutable int most;
	private int running;

	/// Take a turn. False if there is none left.
	private bool take() shared
	{
		if (atomicOp!"+="(running, 1) <= most)
			return true;
		atomicOp!"-="(running, 1);
		return false;
	}

	/// Give a turn back.
	private void give() shared
	{
		atomicOp!"-="(running, 1);
	}
}

/// Output of a git command, taken without waiting for it.
final class GitQuery
{
	/// Run what start gives once there is a turn, keeping up to size bytes. Problems are logged with
	/// description, like "git grep in alice/tools".
	this(shared(Turns) *turns, string description, size_t size, ProcessStream delegate() start)
	{
		this.turns = turns;
		this.description = description;
		this.size = size;
		this.start = start;
		buffer = new ubyte[](64 * 1024);
		limit = MonoTime.currTime + QUERY_SECONDS.seconds;
	}

	/// Take what git wrote since the last call, without waiting. True once the query is over.
	bool advance()
	{
		if (over)
			return true;
		try
			step();
		catch (Exception ex)
		{
			logError("Cannot run %s: %s", description, ex.msg);
			end(Ending.failed);
		}
		return over;
	}

	/// End it early, unless it is over.
	void stop()
	{
		if (over == false)
			end(Ending.failed);
	}

	/// How it ended.
	Ending ending() const { return how; }

	/// What git wrote. Can be cut short anywhere unless complete.
	string output() const { return found.data; }

	/// When to give up. Only changed by tests.
	package MonoTime limit;

private:
	shared(Turns) *turns;
	string description;
	size_t size;
	ProcessStream delegate() start;
	/// Null until its turn
	ProcessStream stream;
	ubyte[] buffer;
	Appender!string found;
	/// True while it has a turn
	bool counted;
	bool over;
	Ending how;

	/// Do what can be done without waiting.
	void step()
	{
		if (stream is null)
		{
			if (turns.take() == false)
			{
				if (MonoTime.currTime >= limit)
					end(Ending.busy);
				return;
			}
			counted = true;
			stream = start();
			limit = MonoTime.currTime + QUERY_SECONDS.seconds;
		}
		while (found.data.length < size)
		{
			ptrdiff_t count = stream.read(buffer);
			if (count == STREAM_WAIT)
			{
				if (MonoTime.currTime >= limit)
					end(Ending.late);
				return;
			}
			if (count < 0)
				throw new GitException("Lost the output");
			if (count == 0)
			{
				int status = end(Ending.complete);
				if (status != 0 && status != 1) // 1 when there is nothing
					throw new GitException("It failed");
				return;
			}
			found.put(cast(const(char)[])buffer[0 .. count]);
		}
		end(Ending.full);
	}

	/// Let go of everything. Status of the process, or 0 without one.
	int end(Ending ending)
	{
		how = ending;
		over = true;
		scope(exit)
			if (counted)
			{
				counted = false;
				turns.give();
			}
		if (stream is null)
			return 0;
		ProcessStream ended = stream;
		stream = null;
		return ended.stop();
	}
}
version (Posix) unittest
{
	import core.thread : Thread;
	import core.time : msecs;
	import std.stdio : File;

	static shared Turns turns = Turns(4);
	GitQuery run(string script)
	{
		return new GitQuery(&turns, "test", 1024 * 1024,
			() => new ProcessStream(["sh", "-c", script], File("/dev/null")));
	}
	GitQuery finish(GitQuery query)
	{
		while (query.advance() == false)
			Thread.sleep(1.msecs);
		return query;
	}
	GitQuery query = finish(run("echo one; sleep 0.05; echo two"));
	assert(query.ending == Ending.complete && query.output == "one\ntwo\n");
	query = finish(run("exit 1"));
	assert(query.ending == Ending.complete && query.output is null);
	assert(finish(run("yes")).ending == Ending.full);
	assert(finish(run("exit 128")).ending == Ending.failed);

	// Would take a minute if any of them was left to finish
	GitQuery[] all;
	foreach (size_t i; 0 .. turns.most)
	{
		all ~= run("exec sleep 60");
		assert(all[$ - 1].advance() == false);
	}
	assert(atomicLoad(turns.running) == turns.most);
	query = run("echo late");
	assert(query.advance() == false && query.stream is null);
	all[0].limit = MonoTime.currTime;
	assert(all[0].advance() && all[0].ending == Ending.late);
	assert(finish(query).output == "late\n");
	all[0] = run("exec sleep 60");
	assert(all[0].advance() == false);
	query = run("echo never");
	query.limit = MonoTime.currTime;
	assert(query.advance() && query.ending == Ending.busy);
	foreach (GitQuery left; all ~ query)
	{
		left.stop();
		left.stop();
	}
	assert(atomicLoad(turns.running) == 0);
}
