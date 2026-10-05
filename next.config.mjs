/** @type {import('next').NextConfig} */
const nextConfig = {
  reactStrictMode: true,
  poweredByHeader: false,
  // pg is a Node-only driver; keep it out of the bundler.
  serverExternalPackages: ['pg'],
};

export default nextConfig;
