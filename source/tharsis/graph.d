/// Commit graph drawing.
module tharsis.graph;

import std.algorithm.searching : canFind;
import tharsis.git : Commit, ObjectId;
import tharsis.html : Html;

/// Height of a commit in pixels. The changelog rows in style.css must match.
enum ROW_HEIGHT = 36;
/// Width of a lane in pixels.
private enum LANE_WIDTH = 14;
/// Lane colors, reused past the last one.
private immutable string[] COLORS = [
	"#577632", "#c67b1c", "#3b6ea5", "#a33b5e", "#6b4fa0", "#2a8a84",
];

/// Line from a commit's row to the next one.
struct Edge
{
	size_t from;
	size_t to;
}

/// Lanes for one commit.
struct GraphRow
{
	/// Lane of the commit itself.
	size_t lane;
	Edge[] edges;
}

/// Assign lanes to commits, which must come before their parents.
GraphRow[] layoutGraph(const(Commit)[] commits)
{
	GraphRow[] rows;
	// Commit each lane leads to, null when free
	string[] lanes;

	size_t laneFor(string id)
	{
		size_t free = lanes.length;
		foreach (size_t i, string lane; lanes)
		{
			if (lane == id)
				return i;
			if (lane is null && free == lanes.length)
				free = i;
		}
		if (free == lanes.length)
			lanes ~= id;
		else
			lanes[free] = id;
		return free;
	}

	foreach (ref const Commit commit; commits)
	{
		GraphRow row;
		row.lane = laneFor(commit.id.toString());
		lanes[row.lane] = null;
		foreach (size_t i, string lane; lanes)
			if (lane !is null)
				row.edges ~= Edge(i, i);
		foreach (size_t i, ref const ObjectId parent; commit.parents)
		{
			// First parents stay in lane, to keep the main line straight
			if (i == 0)
			{
				foreach (ref Edge edge; row.edges)
					if (lanes[edge.from] == parent.toString() && edge.from > row.lane)
					{
						lanes[edge.from] = null;
						edge.to = row.lane;
						lanes[row.lane] = parent.toString();
					}
				if (lanes.canFind(parent.toString()) == false)
					lanes[row.lane] = parent.toString();
			}
			row.edges ~= Edge(row.lane, laneFor(parent.toString()));
		}
		rows ~= row;
	}
	return rows;
}
unittest
{
	static ObjectId id(char c)
	{
		import std.array : replicate;
		return ObjectId.parse([c].idup.replicate(40));
	}

	// Merge a of b and c, both on top of d
	GraphRow[] rows = layoutGraph([
		Commit(id('a'), [id('b'), id('c')]),
		Commit(id('b'), [id('d')]),
		Commit(id('c'), [id('d')]),
		Commit(id('d')),
	]);
	assert(rows[0] == GraphRow(0, [Edge(0, 0), Edge(0, 1)]));
	assert(rows[1] == GraphRow(0, [Edge(1, 1), Edge(0, 0)]));
	assert(rows[2] == GraphRow(1, [Edge(0, 0), Edge(1, 0)]));
	assert(rows[3] == GraphRow(0, null));

	// The side branch b is listed first, a still stays in lane 0
	rows = layoutGraph([
		Commit(id('a'), [id('c'), id('b')]),
		Commit(id('b'), [id('d')]),
		Commit(id('c'), [id('d')]),
		Commit(id('d'), [id('e')]),
		Commit(id('e')),
	]);
	assert(rows[1] == GraphRow(1, [Edge(0, 0), Edge(1, 1)]));
	assert(rows[2] == GraphRow(0, [Edge(1, 0), Edge(0, 0)]));
	assert(rows[3] == GraphRow(0, [Edge(0, 0)]));
	assert(rows[4] == GraphRow(0, null));
}

/// Write rows as an SVG image.
void putGraph(ref Html html, const(GraphRow)[] rows)
{
	import std.algorithm.comparison : max;

	static size_t x(size_t lane) { return lane * LANE_WIDTH + LANE_WIDTH / 2; }
	static size_t y(size_t row) { return row * ROW_HEIGHT + ROW_HEIGHT / 2; }

	size_t width = 1;
	foreach (ref const GraphRow row; rows)
	{
		width = max(width, row.lane + 1);
		foreach (Edge edge; row.edges)
			width = max(width, edge.to + 1);
	}

	html.putf!`<svg width="%s" height="%s" aria-hidden="true">`(
		width * LANE_WIDTH, rows.length * ROW_HEIGHT);
	html.put(`<g fill="none" stroke-width="2">`);
	foreach (size_t i, ref const GraphRow row; rows)
		foreach (Edge edge; row.edges)
		{
			size_t middle = y(i) + ROW_HEIGHT / 2;
			html.putf!`<path stroke="%s" d="M%s %sC%s %s %s %s %s %s"/>`(
				COLORS[max(edge.from, edge.to) % COLORS.length],
				x(edge.from), y(i), x(edge.from), middle,
				x(edge.to), middle, x(edge.to), y(i + 1));
		}
	html.put(`</g>`);
	foreach (size_t i, ref const GraphRow row; rows)
		html.putf!`<circle cx="%s" cy="%s" r="4" fill="%s"/>`(
			x(row.lane), y(i), COLORS[row.lane % COLORS.length]);
	html.put(`</svg>`);
}
