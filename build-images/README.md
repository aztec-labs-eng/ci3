# Build Image

To ensure a consistent environment for developers, and ease of getting started, we provide a development container.

## Visual Studio Code

If you use vscode, the simplest thing to do is install the "Dev Containers" plugin, and open the repo.
You'll be prompted to reload in a dev container, at which point you can open a terminal and bootstrap.
You can connect to your container from outside vscode with e.g.: `docker exec -ti <container_id> /bin/zsh`

Your repo will be mounted at `/workspaces/<repository directory name>`, and your home directory is persisted in a docker volume.

## Running Independently

If you don't use vscode, you can simply run `ci3/build-images/run.sh` from your repository to create and drop into the container.

Your repo will be mounted at `/workspaces/<repository directory name>`, and your home directory is persisted in a docker volume.

## GitHub Codespaces

This is also compatible with GitHub codespaces. Visit the repo at `https://github.com/aztec-labs-eng/aztec-node`.
Press `.`, and open a terminal window. You will be prompted to create a new machine.
You can then continue to work within the browser, or reopen the codespace in your local vscode.

## Building and deploying the build image

The image source is `src/`. Building, pushing and deploying the images (Docker Hub and AMIs) is not yet in ci3.

Each published version has a record in `versions/<version>` with its image digests and AMI ids.
`./bootstrap.sh check <base commit>` validates the records and `NEXT_VERSION`.
A change to `src/` needs a `NEXT_VERSION` that is higher than each published version. Changes that are
made before the next deploy share that number.

## Sysbox

Internal aztec engineers use the mainframe.
If the version number changed a mainframe administrator to update the `/usr/local/bin/launch_sysbox` script.

Users will then need to perform a `sudo halt` to reboot with the new image.
