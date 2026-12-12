# Closely followed conversations

Add a **Closely followed** toggle to channels, threads, direct messages and group messages. When someone reacts to a message in one of these conversations, MFlow should surface it as unread activity, even if the message was read months ago. For example, a 👍 on an old proposal should bring the conversation back to the Inbox and take the reader straight to the proposal.

## User-visible behavior

- Put the toggle beside the existing follow controls and expose it in direct and group conversation menus. Store it per account on this Mac. A user can keep a channel at “Mentions” and closely follow a single thread inside it.
- A closely followed channel or DM includes its root posts and replies. A closely followed thread includes its root and all replies. When both scopes match, show the reaction once, under the thread.
- Capture other people’s reaction additions while MFlow is running and connected. Opening the conversation window is unnecessary. Skip activity from periods when MFlow was closed or disconnected.
- Group pending reactions by target post. Show who reacted, the emoji and a message excerpt, with an action to jump to the post. Count one unread reaction group per target post. Retracting a reaction before it is read removes it from the group. An empty group disappears.
- Keep captured activity across relaunches until read or retracted. Marking a reaction group read clears it locally. In a conversation with both unread posts and reactions, the usual mark-read action clears both through their respective read paths.

## Implementation sequence

1. **Persist the toggle and pending reactions.** Scope both to the server and signed-in user. Identify a channel or DM by channel ID and a thread by root post ID. Record the target post, reactor, emoji and event time so the Inbox can group activity and handle duplicate deliveries.
2. **Handle live events.** Extend the reaction event handling in `Mac/ChatStore.swift`. Decode the reaction and resolve the target post’s channel and thread from the cache, fetching the post on a cache miss when needed. Ignore the current user’s reactions. Apply additions and removals in arrival order even when post lookup is asynchronous.
3. **Merge local activity into the Inbox.** In `Mac/InboxStore.swift`, combine server-derived unread posts with pending local groups when building rows and badge counts. Use the reaction time to surface new activity on an old post. Keep the local data through server refreshes. Use the real post ID for navigation and keep its creation time out of reaction read decisions.
4. **Connect read actions and undo.** Route reaction-only reads through local storage. For mixed rows, preserve the existing Mattermost read behavior for posts. Clear only reaction activity covered by the read action so a reaction arriving during a read stays pending. Extend the existing undo action to restore the local groups it cleared.

## Acceptance checks

- With the conversation window closed and MFlow connected, react from a second account in each supported conversation type. Verify the Inbox row, count and jump target, including for an old reply.
- Closely follow a thread in a mentions-only channel. Reactions elsewhere in the channel should leave the Inbox alone. Then closely follow the channel too and verify a reaction inside the thread appears exactly once.
- Exercise an own reaction, a duplicate event, two people reacting to the same post and one retracting their reaction. Check the actors, emoji and unread count after each step.
- Mark a reaction-only row read and undo it. Verify the local count changes both times and neither action calls a Mattermost read or unread endpoint. Repeat with mixed activity and a new reaction arriving during the read.
- Quit with a pending group, react to a different post while MFlow is closed, then relaunch. Only the saved group should appear. Switch accounts and verify that both the toggle and the group belong to the original account.
