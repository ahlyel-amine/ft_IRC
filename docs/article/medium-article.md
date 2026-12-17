# Building an IRC server from zero: sockets, poll() and a chat protocol from 1988

![Building an IRC server](png/00-cover.png)

*ft_irc is a project from the 42 / 1337 curriculum: write a chat server in C++98 that a real IRC client can connect to. This article explains how such a server works, starting from nothing, then shows how our team built ours, and ends with a practical guide for anyone about to build their own.*

ft_irc was built by a team of three: [jaguar-ks](https://github.com/jaguar-ks), [ahlyel-amine](https://github.com/ahlyel-amine) and [bleuuone](https://github.com/bleuuone). The code is on [GitHub](https://github.com/ahlyel-amine/ft_IRC).

The article has three parts:

- **Part 1** explains networking and IRC from zero. Every term is defined the first time it appears.
- **Part 2** walks through our server, `ircserv`, one stage at a time, with a diagram for each stage.
- **Part 3** is a practical guide: what to build in which order, and what to test.

Every server output in this article is real. It was produced by building the project with `make` and running `./bin/ircserv 6667 pass42` on macOS, with raw `nc` connections, with the irssi 1.4.5 chat client, and with the project's own bots.

---

## Part 1: how IRC and a network server work, from zero

### Clients and servers

A **server** is a program that waits for other programs to contact it. A **client** is a program that does the contacting. Your web browser is a client; the machine that sends you this page runs a server.

For a chat system the picture looks like this: one server in the middle, and many clients connected to it. The clients never talk to each other directly. When alice writes to bob, alice's client sends the text to the server, and the server passes it on to bob's client. That is what **relay** means in *Internet Relay Chat*.

![One server, many clients](png/01-client-server.png)

To find the server, a client needs its **address**. On the internet an address has two parts. The **IP address** (for example `127.0.0.1`, which always means "this same machine") picks the computer. The **port** (a number from 1 to 65535, for example `6667`) picks the program on that computer, because one computer can run many servers at once.

### TCP: a reliable pipe

Client and server talk over **TCP** (Transmission Control Protocol). TCP gives the two programs a **connection**: a two-way pipe of bytes. Whatever one side writes into the pipe comes out at the other side complete and in the same order, or the connection reports an error. TCP takes care of lost and reordered network packets, so the programs never see them.

One property of TCP surprises almost everyone the first time, and we come back to it below: TCP carries a **stream** of bytes, not separate messages.

### Sockets and file descriptors

A program reaches the network through a **socket**: an object inside the operating system's **kernel** (the core of the operating system that controls the hardware) that represents one end of a connection.

The program never touches the socket directly. It gets a **file descriptor**, or **fd**: a small integer such as 3 or 4 that names the socket, just as it would name an open file. The program then passes this number to **system calls**, which are requests to the kernel: "read from fd 4", "write to fd 5".

A TCP server needs five system calls before the first chat message can arrive:

1. `socket()` asks the kernel for a new TCP socket and returns its fd.
2. `bind()` attaches the socket to an address and port, for example port 6667 on every network interface of the machine (`0.0.0.0`).
3. `listen()` turns it into a **listening socket**: one that accepts new connections instead of carrying data. The number given to `listen()` is how many waiting connections the kernel may queue.
4. `accept()` takes one waiting client and returns a **new** fd for that one connection.
5. `recv()` and `send()` read and write bytes on that new fd.

The client side is shorter: `socket()`, then `connect()` to the server's address, then `send()` and `recv()`.

![Five system calls to open a door](png/02-socket-calls.png)

Note the two kinds of fd on the server. The listening fd only ever produces new connections. Each client then has its own fd, and all chat traffic for that client goes through it.

### Blocking, poll() and non-blocking I/O

By default these calls are **blocking**: `recv()` on alice's fd waits, doing nothing, until alice sends something. If the server is waiting inside `recv(alice)`, it cannot read bob's message or accept carol's connection. With one client that is fine; with a hundred it does not work.

There are two common answers. One is to start a thread per client. The other, which the 42 subject requires, is **I/O multiplexing**: one system call that watches many fds at once. The classic calls are `select()` and `poll()`. You give `poll()` an array of `struct pollfd`, one entry per fd, saying which events you care about (`POLLIN`: "there is something to read"; `POLLOUT`: "there is room to write"). `poll()` sleeps until at least one fd is ready (or a timeout runs out), then fills in `revents` for each entry so you know exactly which fds to handle. The server then serves only those fds and calls `poll()` again. This repeating cycle is the server's **event loop**.

![Waiting for one, or watching all](png/03-blocking-vs-poll.png)

The second half of the answer is **non-blocking I/O**. After `fcntl(fd, F_SETFL, O_NONBLOCK)`, a call that would have to wait returns at once with the error `EAGAIN` instead. `poll()` tells you when it is safe to read. Non-blocking mode makes sure a `send()` to a client that has stopped reading can never freeze the whole server: if the kernel's buffer for that client is full, `send()` returns, and the server keeps the rest of the data and tries again when `poll()` reports `POLLOUT`.

### TCP is a stream: you need line framing

Back to the stream property. If a client sends two IRC lines, the server may receive them in one `recv()`, or in three pieces cut at random places. TCP guarantees the bytes and their order, not where the cuts fall.

![TCP delivers a stream, not messages](png/04-tcp-stream.png)

So a server must keep a **buffer** for every client. Each `recv()` appends to it; every complete line (ending in `\r\n`, carriage return plus line feed) is cut off and handled; the unfinished tail stays for next time. IRC limits a line to 512 bytes including the `\r\n` ([RFC 1459, section 2.3](https://www.rfc-editor.org/rfc/rfc1459#section-2.3)). The 42 subject tests exactly this: with `nc`, you type part of a command and press Ctrl-D, which sends what you typed without a newline, then type the rest.

### The IRC protocol

IRC was created by Jarkko Oikarinen in 1988 ([Wikipedia](https://en.wikipedia.org/wiki/IRC)) and described in [RFC 1459](https://www.rfc-editor.org/rfc/rfc1459) (1993), updated by [RFC 2812](https://www.rfc-editor.org/rfc/rfc2812) (2000). An RFC is a published technical standard. The [Modern IRC documentation](https://modern.ircdocs.horse/) describes how today's servers and clients actually behave.

The protocol is plain text: one message per line, words separated by spaces. A message has up to four parts:

- an optional **prefix** starting with `:`, saying who sent it, in the form `nick!user@host`. Servers add it when they relay a message; a client never needs to send one;
- a **command**, such as `PRIVMSG`, or a three-digit **numeric reply** code;
- **parameters** separated by spaces;
- an optional **trailing** parameter that starts with `:` and may contain spaces. It runs to the end of the line.

![Anatomy of an IRC line](png/05-irc-message.png)

The prefix cannot contain a space: the first space ends it.

Numeric replies are how a server answers. `001` is the welcome. Codes in the 400s are errors, for example `433` "Nickname is already in use" or `461` "Not enough parameters".

### Users, channels and operators

Every connected user has a **nickname** (nick) that no one else may use at the same time. A **channel** is a named chat room whose name starts with `#`. Whoever first joins a channel creates it and becomes its **operator**, shown as `@nick`. Operators manage the channel:

- `KICK` removes a member;
- `INVITE` lets someone into an invite-only channel;
- `TOPIC` changes the channel's topic line;
- `MODE` changes the channel's **modes**: `i` invite only, `t` only operators change the topic, `k` a key (password) is needed to join, `o` give or take operator status, `l` a limit on the number of members.

Users can also send a **private message** straight to another nick, with no channel involved.

![Users, channels and operators](png/06-irc-world.png)

### Registration

A new connection must **register** before it can do anything else. The client sends three lines: `PASS` with the server's password, `NICK` with a nickname, and `USER` with a username and a real name. When all three are accepted, the server replies with the welcome numerics `001`, `002`, `003`.

![Registration](png/07-registration.png)

That is everything needed to understand an IRC server. The rest of this article is about how ours does it.

---

## Part 2: how our ft_irc does it

### Start-up

`ircserv` takes two arguments, a port and a password:

```
./bin/ircserv 6667 pass42
```

`main()` checks the arguments, sets a `SIGINT` handler so Ctrl-C ends the loop cleanly, and ignores `SIGPIPE`. Without that, writing to a client that has just disconnected would kill the server. The port must contain only digits and be at least 1024; the password may contain only letters and digits.

The listening socket is created on the first pass of the loop by `SocketListen()`: `getaddrinfo("0.0.0.0", port)`, `socket()`, `setsockopt(SO_REUSEADDR)` (so a restarted server can bind the port again at once), `bind()`, `listen(fd, 128)`.

### Three classes hold everything

![Three classes hold the whole server](png/08-architecture.png)

There is exactly one `Server` object. It holds the array for `poll()` (`vector<pollfd> ClFds`, whose first entry is the listening socket), every client (`map<int, Client>`, keyed by socket fd) and every channel (`map<string, Channel*>`, keyed by name).

A `Client` holds what the server knows about one connection: its fd, nickname, username, real name, whether it has registered, its input buffer, and the list of channels it has joined.

A `Channel` holds its name, topic, key and limit, three lists of `Client*` (members, operators, invited users) and four booleans for the modes `i`, `l`, `k` and `t`. The channel's pointers point at the `Client` objects inside the server's map. That is safe because a `std::map` never moves its elements in memory, and a client is removed from every channel before it is erased from the map.

### The main loop

![The main loop](png/09-main-loop.png)

`main()` calls `launchServer()` in a loop until Ctrl-C. Each call is one round: `poll()` over all fds, then, for each fd with `POLLIN`:

- the listening fd: `JoinServer()` calls `accept()`, stores a new `Client` and adds its fd to the `poll()` array;
- a client fd: `ReplyToClient()` calls `recv()`. A result of 0 or less means the client has gone; the server tells its channels with a `QUIT` and removes it.

`poll()` is called with a timeout of 0, which means "return at once", and each new fd goes through `fcntl()` with `O_NONBLOCK` before it is added to the array.

### From bytes to lines

![One buffer per client](png/10-line-buffer.png)

Each client has a string buffer. `ReplyToClient()` appends what `recv()` returned. If the buffer has no `'\n'` yet, it simply waits, so a command typed in pieces with Ctrl-D in `nc` works. Once there is a newline, `BufferFeed()` splits the buffer into lines, strips a trailing `'\r'` (so lines ending in a bare `\n` also work) and runs each non-empty line.

### From a line to a command: the dispatch table

![From a line to a member function](png/11-dispatch.png)

`Client::ParsAndExec()` handles one line in four steps.

1. **Split.** `setCmd()` cuts the line at spaces, and at the first `:` takes the rest of the line as one final word: `privmsg #lab :hello there` becomes `["privmsg", "#lab", "hello there"]`. The command word is then uppercased, so `join` and `JOIN` mean the same.
2. **Gate.** Before registration only `PASS`, `NICK`, `USER` and `QUIT` are accepted. Anything else gets `451 :You have not registered`.
3. **Look up and call.** Every command is a member function of `Client`, stored in a map from command name to member-function pointer:

   ```cpp
   map<string, bool (Client::*)(vector<string>)> DoCmd;
   // in the constructor:
   this->DoCmd["PRIVMSG"] = &Client::SendPrvMsg;   // 16 entries in total
   // in ParsAndExec():
   rt = (this->*DoCmd[this->Cmd[0]])(this->Cmd);
   ```

   A name that is not in the map gets `421 :Unknown command`. Adding a command means writing one function and adding one line to the constructor.
4. **Welcome.** If `PASS`, `NICK` and `USER` have now all succeeded, the server sends `001` to `003` once:

   ```
   :IRCserv.1337.ma 001 alice :Welcome to Kamikazi network, alice
   :IRCserv.1337.ma 002 alice :Your host is [IRCserv.1337.ma], running version 0.1.0
   :IRCserv.1337.ma 003 alice :This Server[IRCserv.1337.ma] was created on Thu Dec 17 19:53:24 2026
   ```

Replies go through two helpers: one builds numeric replies (`:IRCserv.1337.ma <code> <nick> …`), the other builds relayed messages (`:nick!name@host COMMAND target :text`) for one client or for every member of a channel.

### Channels: JOIN and its four gates

![JOIN: four gates in a row](png/12-join-checks.png)

`JOIN #lab,#priv sekret` is split into a queue of channel names and a queue of keys. A name must start with `#`, be 2 to 51 characters long and contain no space, comma, colon or control character; otherwise the reply is `476`.

If the channel does not exist, it is created and the joiner becomes its first member and operator. If it exists, the join goes through four checks in a row, each with its own error: the key (`475`), the member limit (`471`), "already a member" (`443`), and the invitation for an invite-only channel (`473`; a successful join uses the invitation up). When all four pass, everyone in the channel, the newcomer included, sees the join, and the newcomer gets the member list:

```
:bob!Bob@127.0.0.1 JOIN #lab
:IRCserv.1337.ma 353 bob = #lab :@alice bob
:IRCserv.1337.ma 366 bob #lab :End of /NAMES list.
```

`PART` leaves a channel; `PRIVMSG #lab :text` reaches every member except the sender; `KICK`, `INVITE` and `TOPIC` follow the operator rules from Part 1. When the last operator leaves with members remaining, the first member is made operator and the channel sees `MODE #lab +o <nick>`. An empty channel is deleted.

### MODE

![MODE: flags into a queue, arguments in order](png/13-mode-parser.png)

`MODE #lab` alone lists the channel's flags (`324`). With a modestring, only an operator gets through. The modestring is read into a queue of (sign, letter) pairs, then each pair is handled by its own small function, taking arguments from the rest of the line in order: `k` takes a key, `o` a nick, `+l` a number. Each change that takes effect is announced to the channel on its own line.

### The part we are proudest of: the whole thing working together

If we had to pick one part to be proudest of, it would not be a single file or function but the whole project. So this section is about what only exists when every piece works at once.

![The whole system, end to end](png/14-whole-system.png)

ft_irc is a small, complete system. A real chat client, irssi, connects to it with no special settings, registers, joins channels, sets modes and kicks members. Next to the server run two bots, built from the same repository: separate programs that connect over TCP and register with `PASS`, `NICK` and `USER` like any user. **Emet** answers `DATE` (and `BTCPRICE`, through libcurl); **AnonyMsg** makes `ANONYMSG` work. `docker-compose up` builds and starts all three programs.

Here is one request going all the way around, taken from a test run. carol types `DATE`. The server finds the client named Emet and forwards the request to it. The bot, which is just another client of our own server, parses the line and answers with an ordinary `PRIVMSG`, which the server relays back to carol:

```
:Emet!Emet@127.0.0.1 PRIVMSG carol :Thu Dec 17 20:06:14 2026
```

`ANONYMSG dave :you left your laptop open` works differently: the server checks that AnonyMsg is online and then writes the message to dave itself, with AnonyMsg's name as the sender:

```
:AnonyMsg!AnonyMsg@127.0.0.1 PRIVMSG dave :you left your laptop open
```

Every piece from the earlier sections is involved: `poll()` notices carol's bytes, the buffer produces a line, the dispatch table finds the handler, the server talks to a second client that is itself built on the same protocol, and the answer goes back through the same path. Three programs and a third-party client, all speaking one protocol.

---

## Part 3: a practical guide to building your own IRC server

### A build order that tests itself

![A build order that tests itself](png/15-build-order.png)

Build in an order where every step can be tested with `nc` before the next one starts.

1. **Echo server.** `socket`, `bind`, `listen`, `accept` one client, send back what it says. Test: `nc localhost 6667`.
2. **The `poll()` loop.** Many clients at once. Set `O_NONBLOCK` with `F_SETFL`, give each client an output buffer, ask for `POLLOUT` only while that buffer is not empty. Test: three `nc` windows at once, and one that never reads.
3. **Line framing.** A per-client input buffer, split on `\r\n`, keep the tail, cap the length at 512 bytes. Test: `nc` with Ctrl-D halves.
4. **Parser and dispatch table.** Prefix, command, parameters, trailing parameter; a map from command name to handler; `421` for the rest.
5. **Registration.** `PASS`, `NICK`, `USER`, the `451` gate, `001` to `004`, and `PING` answered with `PONG`. Test: irssi connects and stays connected.
6. **PRIVMSG between nicks**, with the prefix `nick!username@host`.
7. **Channels.** `JOIN`, `PART`, `QUIT`, channel messages, `353` and `366`, empty channels deleted.
8. **Operators.** `KICK`, `INVITE`, `TOPIC`, `MODE` with `i t k o l`, `482` for non-operators, and a new operator when the last one leaves.

Steps 1 to 3 are where most of the difficulty is. Everything after step 4 is adding entries to a table.

### Test cases

These are the cases we ran for this article. Each was run against `ircserv` with `nc` or a small Python client, and the ones marked *irssi* also through irssi 1.4.5. They are worth running against any server.

**Registration**

- `PASS wrong` → `464 :Password incorrect`.
- `JOIN #x` before registering → `451`.
- `NICK` with a nickname already in use → `433`.
- `NICK 9bad` → `432 :Erroneus nickname`.
- `USER` with too few words → `461`.
- irssi connects with default settings and gets the welcome. *irssi*
- irssi sends `CAP LS 302` before registering. A server without capability support may answer `421`, which clients take as "no capabilities" ([IRCv3](https://ircv3.net/specs/extensions/capability-negotiation)). Ours answers `451`, and irssi registers normally. *irssi*

**Messages**

- `PRIVMSG nobody :x` → `401`.
- `PRIVMSG #lab :x` from someone not in `#lab` → `404`.

**Channels and operators**

- The first `JOIN` makes you `@` in the `353` list.
- `MODE #c +k key`, then `JOIN #c` without the key → `475`; with it → success.
- `MODE #c +l 1`, then a second `JOIN` → `471`.
- `MODE #c +i`, `JOIN` → `473`; after `INVITE` → success.
- `MODE #c +t`, then `TOPIC #c :x` from a non-operator → `482`.
- `KICK #c nick` from a non-operator → `482`; from an operator, everyone sees the `KICK`. *irssi*
- The last operator leaves while others remain: someone must become operator.

**Robustness**

- Send a command in two halves with a pause in between (Ctrl-D in `nc`).
- Every command with zero words, too few, and too many.
- Kill a client with Ctrl-C in `nc`: the others see a `QUIT` and the channel lists stay correct.

### Further reading

- [RFC 1459](https://www.rfc-editor.org/rfc/rfc1459) and [RFC 2812](https://www.rfc-editor.org/rfc/rfc2812), the IRC standards.
- [Modern IRC documentation](https://modern.ircdocs.horse/), which describes what current clients expect.
- [Beej's Guide to Network Programming](https://beej.us/guide/bgnet/), the classic introduction to sockets.
- The manual pages for [poll(2)](https://man7.org/linux/man-pages/man2/poll.2.html) and [fcntl(2)](https://man7.org/linux/man-pages/man2/fcntl.2.html).
- Our [architecture document](https://github.com/ahlyel-amine/ft_IRC/blob/main/docs/ARCHITECTURE.md), with every command and reply code.

*ft_irc was written by jaguar-ks, ahlyel-amine and bleuuone at 1337 (42 network).*
