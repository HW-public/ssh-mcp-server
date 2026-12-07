import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { loadConfig } from './config.js';
import { HostRegistry } from './ssh/registry.js';
import { createServer } from './server.js';

async function main(): Promise<void> {
  const config = loadConfig();
  const registry = new HostRegistry();

  for (const host of config.hosts) {
    registry.add(host);
    console.error(`Host '${host.name}' (${host.host}:${host.port}) configured`);
  }

  if (config.hosts.length === 0) {
    console.error('No hosts configured; use add_host to connect at runtime.');
  } else {
    console.error(`Default host: '${config.defaultHostName}'`);
  }

  const server = createServer(config, registry);
  await server.connect(new StdioServerTransport());
  console.error('ssh-mcp-server running on stdio');
}

main().catch((error) => {
  console.error('Fatal error:', error);
  process.exit(1);
});
