"""Plain TCP in, TLS out: lets a webmail reach a mail server's TLS ports with `tls: none`, as the old
webmail on the moved server reaches the mailboxes on the other two. The new install's webmail trusts
only the public certificate authorities, so it can't take the test CA's certificates itself.

    relay.py CA_FILE LISTEN_PORT=HOST:PORT...
"""

import asyncio
import ssl
import sys


async def pipe(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    finally:
        writer.close()


def relay(context, host, port):
    async def handle(reader, writer):
        try:
            up_reader, up_writer = await asyncio.open_connection(host, port, ssl=context, server_hostname=host)
        except OSError as err:
            print(f"relay to {host}:{port}: {err}", file=sys.stderr, flush=True)
            writer.close()
            return
        for result in await asyncio.gather(pipe(reader, up_writer), pipe(up_reader, writer), return_exceptions=True):
            if isinstance(result, Exception) and not isinstance(result, ConnectionError):
                print(f"relay to {host}:{port}: {result!r}", file=sys.stderr, flush=True)

    return handle


async def main():
    context = ssl.create_default_context(cafile=sys.argv[1])
    servers = []
    for spec in sys.argv[2:]:
        listen, target = spec.split("=")
        host, port = target.rsplit(":", 1)
        servers.append(await asyncio.start_server(relay(context, host, int(port)), "0.0.0.0", int(listen)))
    await asyncio.gather(*(server.serve_forever() for server in servers))


asyncio.run(main())
