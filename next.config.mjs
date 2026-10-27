/** @type {import('next').NextConfig} */
const nextConfig = {
  reactStrictMode: true,
  poweredByHeader: false,
  // pg is a Node-only driver; keep it out of the bundler.
  serverExternalPackages: ['pg'],
  // sales files from accounting software (xlsx) and the free scan: up to 5 MB per upload
  experimental: { serverActions: { bodySizeLimit: '6mb' } },
};

export default nextConfig;
