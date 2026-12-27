/// Output of a process, taken without waiting for it.
module tharsis.stream;

import std.process : kill, Pid, wait;
import std.stdio : File;
import ddhttpd : STREAM_ABORT, STREAM_WAIT;

/// Process whose output feeds an HTTP reply.
///
/// The server calls read from its event loop, where waiting on the process
/// would stall every other connection of that thread.
final class ProcessStream
{
	/// Start command, with input as its standard input. Variables in environment
	/// are added to the current ones.
	this(string[] command, File input, string[string] environment = null)
	{
		import std.process : Config, spawnProcess;
		import std.stdio : stderr;

		File writeEnd;
		version (Posix)
		{
			import core.sys.posix.fcntl : F_GETFL, F_SETFL, fcntl, O_NONBLOCK;
			import std.exception : errnoEnforce;
			import std.socket : Socket, SocketOption, SocketOptionLevel, socketPair;

			// NOTE: Not a pipe. The server retries empty streams every 10 ms, so what
			//       fits in between caps the speed, and Linux shrinks pipes to 8 KiB
			//       for users having many of them.
			Socket[2] link = socketPair();
			link[1].setOption(SocketOptionLevel.SOCKET, SocketOption.SNDBUF, 1024 * 1024); // Or the most allowed
			output.fdopen(link[0].release(), "rb");
			writeEnd.fdopen(link[1].release(), "wb");
			int fd = output.fileno;
			errnoEnforce(fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0);
		}
		else
		{
			import std.process : pipe, Pipe;
			Pipe link = pipe();
			output = link.readEnd;
			writeEnd = link.writeEnd;
		}
		pid = spawnProcess(command, input, writeEnd, stderr, environment, Config.none);
	}

	/// Take what is ready, as a ddhttpd StreamReader.
	ptrdiff_t read(ubyte[] buffer)
	{
		version (Posix)
		{
			import core.stdc.errno : EAGAIN, EINTR, errno;
			import core.sys.posix.unistd : posixRead = read;
			ptrdiff_t count = posixRead(output.fileno, buffer.ptr, buffer.length);
			if (count < 0)
				return errno == EAGAIN || errno == EINTR ? STREAM_WAIT : STREAM_ABORT;
		}
		else version (Windows)
		{
			import core.sys.windows.windows : DWORD, ERROR_BROKEN_PIPE, GetLastError,
				PeekNamedPipe, ReadFile;
			DWORD count;
			if (PeekNamedPipe(output.windowsHandle, null, 0, null, &count, null))
			{
				if (count == 0)
					return STREAM_WAIT;
				if (ReadFile(output.windowsHandle, buffer.ptr, cast(DWORD)buffer.length, &count, null) == 0)
					return STREAM_ABORT;
			}
			else if (GetLastError() != ERROR_BROKEN_PIPE)
				return STREAM_ABORT;
		}
		if (count == 0)
			ended = true;
		return count;
	}

	/// End the process, early if it still has output. Its status.
	int stop()
	{
		if (ended == false)
			kill(pid);
		output.close();
		return wait(pid);
	}

	/// Wait for the process to end by itself, dropping what it still outputs.
	void finish()
	{
		import core.thread : Thread;
		import core.time : msecs;
		ubyte[] buffer = new ubyte[](4096);
		ptrdiff_t count;
		while ((count = read(buffer)) > 0 || count == STREAM_WAIT)
			if (count == STREAM_WAIT)
				Thread.sleep(10.msecs);
		stop();
	}

	/// True once the process closed its output.
	bool isOver() const { return ended; }

private:
	Pid pid;
	File output;
	/// Set once the process closed its output
	bool ended;
}
version (Posix) unittest
{
	import core.thread : Thread;
	import core.time : msecs;
	import std.stdio : stdin;

	ubyte[] buffer = new ubyte[](16);
	ProcessStream stream = new ProcessStream(["sh", "-c", "sleep 0.1; echo hello"], stdin);
	assert(stream.read(buffer) == STREAM_WAIT);
	ptrdiff_t count;
	while ((count = stream.read(buffer)) == STREAM_WAIT)
		Thread.sleep(5.msecs);
	assert(cast(string)buffer[0 .. count] == "hello\n");
	while ((count = stream.read(buffer)) == STREAM_WAIT)
		Thread.sleep(5.msecs);
	assert(count == 0);
	assert(stream.stop() == 0);

	stream = new ProcessStream(["sh", "-c", "echo dropped; sleep 0.1; exit 3"], stdin);
	stream.finish();
	assert(wait(stream.pid) == 3);

	// Would take a minute if it was left to finish
	stream = new ProcessStream(["sleep", "60"], stdin);
	stream.stop();
	assert(wait(stream.pid) < 0);
}
