module.exports = {
  apps: [
    {
      name: "fexa-backend",
      script: "./server.js",
      cwd: "/home/ubuntu/fexa/backend",
      instances: 1,
      exec_mode: "fork",
      autorestart: true,
      watch: false,
      max_memory_restart: "512M",
      kill_timeout: 10000,
      listen_timeout: 10000,
      merge_logs: true,
      time: true,
      out_file: "/home/ubuntu/.pm2/logs/fexa-backend-out.log",
      error_file: "/home/ubuntu/.pm2/logs/fexa-backend-error.log",
      // Do not hardcode NODE_ENV here so backend/.env remains the single source of truth
    },
  ],
};
