# Deploying on Fly.io

The main goal for this guide is to get a Phoenix application running on [Fly.io](https://fly.io).

Fly.io maintains their own guide for Elixir/Phoenix here: [Fly.io/docs/elixir/getting-started/](https://fly.io/docs/elixir/getting-started/). We will keep this guide up but for the latest and greatest check with them!

## What we'll need

The only thing we'll need for this guide is a working Phoenix application. For those of us who need a simple application to deploy, please follow the [Up and Running guide](https://phoenix.hexdocs.pm/up_and_running.html).

You can just:

```console
$ mix phx.new my_app
```

## Sections

Let's separate this process into a few steps, so we can keep track of where we are.

- Install the Fly.io CLI
- Sign up for Fly.io
- Deploy the app to Fly.io
- Clustering your application
- Extra Fly.io tips
- Helpful Fly.io resources

## Installing the Fly.io CLI

Follow the instructions [here](https://fly.io/docs/getting-started/installing-flyctl/) to install Flyctl, the command-line interface for the Fly.io platform.

## Sign up for Fly.io

We can [sign up for an account](https://fly.io/docs/getting-started/log-in-to-fly/) using the CLI.

```console
$ fly auth signup
```

Or sign in.

```console
$ fly auth login
```

New accounts start on the [Free plan](https://docs.fly.io/about/free-plan/). Without a credit card you get a one-time $1 credit that lasts 7 days, and Machines stop after 5 minutes of runtime. Adding a card gives you $5 of usage every month, which covers a $4 Developer Managed Postgres cluster. See the [pricing](https://docs.fly.io/about/pricing/) page for more details.

## Deploy the app to Fly.io

To tell Fly about your application, run `fly launch` in the directory with your source code. This creates and configures a Fly.io app, with a [Managed Postgres](https://docs.fly.io/postgres/) database.

```console
$ fly launch --db=mpg
```

The `--db=mpg` flag is for apps that use Phoenix's default Postgres adapter. If your app doesn't use a database, run `fly launch --no-db` instead.

This scans your source, detects the Phoenix project, and runs `mix phx.gen.release --docker` for you! This creates a Dockerfile for you.

The `fly launch` command walks you through a few questions.

- You can name the app or have it generate a random name for you.
- Choose an organization (defaults to `personal`). Organizations are a way of sharing applications and resources between Fly.io users.
- Choose a region to deploy to. Defaults to the nearest Fly.io region. You can check out the [complete list of regions here](https://fly.io/docs/reference/regions/).
- Creates a Managed Postgres cluster and sets `DATABASE_URL` on your app. On the Free plan this is the $4 Developer plan, and you can have one cluster. On other plans it picks Basic, and shows the plan and its price before creating it.
- Builds the Dockerfile.
- Deploys your application!

The `fly launch` command also created a `fly.toml` file for you. This is where you can set ENV values and other config.

### Storing secrets on Fly.io

You may also have some secrets you'd like to set on your app.

Use [`fly secrets`](https://fly.io/docs/reference/secrets/#setting-secrets) to configure those.

```console
$ fly secrets set MY_SECRET_KEY=my_secret_value
```

### Deploying again

When you want to deploy changes to your application, use `fly deploy`.

```console
$ fly deploy
```

Note: On Apple Silicon (M1) computers, docker runs cross-platform builds using qemu which might not always work. If you get a segmentation fault error like the following:

```console
 => [build  7/17] RUN mix deps.get --only
 => => # qemu: uncaught target signal 11 (Segmentation fault) - core dumped
```

You can use fly's remote builder by adding the `--remote-only` flag:

```console
$ fly deploy --remote-only
```

You can always check on the status of a deploy

```console
$ fly status
```

Check your recent app logs

```console
$ fly logs --no-tail
```

If everything looks good, open your app on Fly

```console
$ fly apps open
```

## Clustering your application

Elixir and the Erlang VM have the incredible ability to be clustered together and pass messages seamlessly between nodes. Phoenix comes with all of the knobs in place, you only need to set the appropriate environment variables before deploying.

If you used `fly launch` to deploy your app, those environment variables are already in place, if not, open up `rel/env.sh.eex` and add:

```sh
export ERL_AFLAGS="-proto_dist inet6_tcp"
export RELEASE_DISTRIBUTION="name"
export RELEASE_NODE="${FLY_APP_NAME}-${FLY_IMAGE_REF##*-}@${FLY_PRIVATE_IP}"

export ECTO_IPV6="true"
export DNS_CLUSTER_QUERY="${FLY_APP_NAME}.internal"
```

The first three environment variables are managed by Elixir and the Erlang/VM:

  * `ERL_AFLAGS` - configures Erlang to use IPv6 for its distribution
  * `RELEASE_DISTRIBUTION` - configures Erlang to named nodes
  * `RELEASE_NODE` - attaches a name to the node, using Fly's app name and deploy reference

The last two are handled by your `config/runtime.exs`:

  * `ECTO_IPV6` - connect to the database using IPv6
  * `DNS_CLUSTER_QUERY` - configures your app to find other nodes using the given DNS query

## Extra Fly.io tips

### Getting an IEx shell into a running node

Elixir supports getting a IEx shell into a running production node.

First we need an [SSH Shell](https://fly.io/docs/flyctl/ssh/) to our machine on Fly.io.

```console
$ fly ssh console
Connecting to fdaa:0:1da8:a7b:ac4:b204:7e29:2... complete
```

If it says no Machine is started, your app has stopped while idle. Open it in the browser to start it again.

If all has gone smoothly, then you have a shell into the machine! Now we just need to launch our remote IEx shell. The deployment Dockerfile was configured to pull our application into `/app`. So the command for an app named `my_app` looks like this:

```console
$ /app/bin/my_app remote
Erlang/OTP 23 [erts-11.2.1] [source] [64-bit] [smp:1:1] [ds:1:1:10] [async-threads:1]

Interactive Elixir (1.11.2) - press Ctrl+C to exit (type h() ENTER for help)
iex(my_app@fdaa:0:1da8:a7b:ac4:b204:7e29:2)1>
```

Now we have a running IEx shell into our node! You can safely disconnect using CTRL+C, CTRL+C.

#### Running multiple instances

There are two ways to run multiple instances.

1. Scale our application to have multiple instances in one region.
2. Add an instance to another region (multiple regions).

`fly launch` sets Machines to stop when idle and start again on incoming requests, and a stopped instance doesn't show up in `Node.list`. To keep every instance running, set this in the `[http_service]` section of `fly.toml` and deploy. Machines that never stop cost more, and without a credit card the Free plan still stops them after 5 minutes.

```toml
[http_service]
  auto_stop_machines = 'off'
```

```console
$ fly deploy
```

A Machine that was already stopped stays stopped after the deploy. If `fly status` shows one, start it with `fly machine start`.

Let's first start with a baseline of our deployment.

```console
$ fly status
...
Machines
 PROCESS │ ID             │ VERSION │ REGION │ STATE   │ ROLE │ CHECKS │ LAST UPDATED
 app     │ 84e690b2d69198 │ 4       │ sjc    │ started │      │        │ 2026-12-18T01:28:08Z
 app     │ 8edded2f04d428 │ 4       │ sjc    │ started │      │        │ 2026-12-18T01:28:23Z
```

#### Scaling in a single region

`fly launch` already started two instances in our current region. To change that number, use `fly scale count`. The Free plan allows up to 3 Machines.

Let's make sure they are clustered together. From an IEx shell, we can ask the node we're connected to, what other nodes it can see.

```console
$ fly ssh console -C "/app/bin/my_app remote"
```

```elixir
iex(my-app-1234@fdaa:0:1da8:a7b:ac2:f901:4bf7:2)1> Node.list
[:"my-app-1234@fdaa:0:1da8:a7b:ac4:eb41:19d3:2"]
```

The IEx prompt is included to help show the IP address of the node we are connected to. Then getting the `Node.list` returns the other node. Our instances are connected and clustered!

#### Scaling to multiple regions

Fly makes it easy to deploy instances closer to your users. Through the magic of DNS, users are directed to the nearest region where your application is located. You can read more about [Fly.io regions here](https://fly.io/docs/reference/regions/).

Starting from our baseline running in `sjc` which is San Jose, California (US), let's add an instance in `iad` which is Ashburn, Virginia (US). This puts an instance on both coasts of the US. If your app already runs in `iad` (see `primary_region` in `fly.toml`), pick a different region.

```console
$ fly scale count 1 --region iad
```

Now the status shows our instances spread across 2 regions!

```console
$ fly status
...
Machines
 PROCESS │ ID             │ VERSION │ REGION │ STATE   │ ROLE │ CHECKS │ LAST UPDATED
 app     │ 84e690b2d69198 │ 5       │ sjc    │ started │      │        │ 2026-12-18T01:29:36Z
 app     │ 86ed06be332208 │ 5       │ iad    │ started │      │        │ 2026-12-18T01:29:23Z
 app     │ 8edded2f04d428 │ 5       │ sjc    │ started │      │        │ 2026-12-18T01:29:51Z
```

Let's ensure they are clustered together.

```console
$ fly ssh console -C "/app/bin/my_app remote"
```

```elixir
iex(my-app-1234@fdaa:0:1da8:a7b:ac2:cdf6:c422:2)1> Node.list
[:"my-app-1234@fdaa:0:1da8:a7b:ab2:a8e:6666:2",
 :"my-app-1234@fdaa:0:1da8:a7b:ac4:eb41:19d3:2"]
```

We have instances of our application deployed to the West and East coasts of the North American continent and they are clustered together! Our users will automatically be directed to the server nearest them.

The Fly.io platform has built-in distribution support making it easy to cluster distributed Elixir nodes in multiple regions.

## Helpful Fly.io resources

Open the Dashboard for your account

```console
$ fly dashboard
```

Deploy your application

```console
$ fly deploy
```

Show the status of your deployed application

```console
$ fly status
```

Access and tail the logs

```console
$ fly logs
```

Scaling your application up or down

```console
$ fly scale count 2
```

Refer to the [Fly.io Elixir documentation](https://fly.io/docs/getting-started/elixir) for additional information.

[The Fly.io docs](https://fly.io/docs/) covers things like:

* [Status](https://fly.io/docs/flyctl/status/) and [logs](https://fly.io/docs/monitoring/logging-overview/)
* [Custom domains](https://fly.io/docs/networking/custom-domain/)
* [Certificates](https://fly.io/docs/networking/custom-domain-api/)

## Troubleshooting

See [Troubleshooting](https://fly.io/docs/getting-started/troubleshooting/) and [Elixir Troubleshooting](https://fly.io/docs/elixir/the-basics/troubleshooting/)

Visit the [Fly.io Community](https://community.fly.io/) to find solutions and ask questions.
