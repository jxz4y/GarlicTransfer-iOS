"""Opt-in Discord slash commands; no message-content intent or raw log storage."""
import asyncio
import json
import os
import urllib.request
import urllib.error
import discord
from discord import app_commands
from diagnostics import MAX_LOG, explanation, summary, report

REPO = "jxz4y/GarlicTransfer-iOS"
API = "https://api.github.com/repos/" + REPO

def fetch_json(url):
    # All callers use fixed public endpoints. No user-supplied URLs or credentials.
    req = urllib.request.Request(url, headers={"User-Agent": "GarlicDiagnostics/1", "Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=10) as response:
        data = response.read(2 * 1024 * 1024 + 1)
    if len(data) > 2 * 1024 * 1024:
        raise ValueError("Response too large")
    return json.loads(data)

class Bot(discord.Client):
    def __init__(self, guild_id):
        super().__init__(intents=discord.Intents.none(), allowed_mentions=discord.AllowedMentions.none())
        self.tree = app_commands.CommandTree(self)
        self.guild = discord.Object(id=guild_id)
    async def setup_hook(self):
        self.tree.copy_global_to(guild=self.guild)
        await self.tree.sync(guild=self.guild)

def create_bot(guild_id):
    bot = Bot(guild_id)
    tree = bot.tree

    async def reply(interaction, text):
        await interaction.followup.send(text[:1900], ephemeral=True, allowed_mentions=discord.AllowedMentions.none())

    async def analyze_attachment(interaction, attachment, formatter):
        await interaction.response.defer(ephemeral=True, thinking=True)
        if attachment.size > MAX_LOG or not attachment.filename.lower().endswith(".txt"):
            return await reply(interaction, "Choose a reviewed UTF-8 .txt diagnostic log, up to 256 KiB.")
        try:
            data = await asyncio.wait_for(attachment.read(), timeout=15)
            result = formatter(data)
        except (ValueError, UnicodeError, discord.HTTPException, asyncio.TimeoutError):
            result = "Unable to read the text log. Export it again from GarlicTransfer."
        await reply(interaction, result)

    @tree.command(name="error", description="Explain a GarlicTransfer diagnostic code")
    async def error(interaction: discord.Interaction, code: str):
        await interaction.response.send_message(explanation(code), ephemeral=True)

    @tree.command(name="diagnose", description="Analyze a sanitized text log you choose to upload")
    async def diagnose(interaction: discord.Interaction, log: discord.Attachment):
        await analyze_attachment(interaction, log, summary)

    @tree.command(name="report", description="Prepare a support report from a sanitized text log")
    async def report_command(interaction: discord.Interaction, log: discord.Attachment):
        await analyze_attachment(interaction, log, report)

    @tree.command(name="build", description="Check a recent developer IPA build number")
    async def build(interaction: discord.Interaction, number: int):
        await interaction.response.defer(ephemeral=True, thinking=True)
        if number <= 88:
            return await reply(interaction, "Enter a recent developer IPA build number.")
        try:
            data = await asyncio.to_thread(fetch_json, API + "/actions/workflows/ios.yml/runs?branch=developer&per_page=100")
            run = next((r for r in data["workflow_runs"] if r["run_number"] + 88 == number), None)
            if not run:
                return await reply(interaction, "Build not found among the latest 100 developer runs.")
            result = run.get("conclusion") or run.get("status") or "unknown"
            return await reply(interaction, f"Build {number} (workflow #{run['run_number']}): {result}. CI success is not device testing.\nhttps://github.com/{REPO}/actions/runs/{int(run['id'])}")
        except (OSError, ValueError, KeyError, TypeError):
            await reply(interaction, "GitHub build information is unavailable.")

    @tree.command(name="status", description="Check whether the public GarlicSaves stats endpoint responds")
    async def status(interaction: discord.Interaction):
        await interaction.response.defer(ephemeral=True, thinking=True)
        try:
            data = await asyncio.to_thread(fetch_json, "https://garlicsaves.com/api/v1/stats")
            if not isinstance(data, dict):
                raise ValueError("Invalid stats")
            closed = data.get("free_queue_closed")
            state = "Free queue closed." if closed is True else ("Free queue reported open." if closed is False else "Free queue closure not reported.")
            await reply(interaction, "GarlicSaves statistics endpoint responded. " + state + " This does not verify processing or authorization.")
        except (OSError, ValueError, TypeError):
            await reply(interaction, "Statistics endpoint unavailable. This does not establish a server-wide outage.")

    @tree.command(name="knownissues", description="Find recent open GarlicTransfer issue reports")
    async def knownissues(interaction: discord.Interaction):
        await interaction.response.defer(ephemeral=True, thinking=True)
        try:
            data = await asyncio.to_thread(fetch_json, API + "/issues?state=open&per_page=30")
            ids = [int(item["number"]) for item in data if "pull_request" not in item][:8]
            await reply(interaction, "Recent open reports (not necessarily confirmed bugs):\n" + "\n".join(f"https://github.com/{REPO}/issues/{i}" for i in ids) if ids else "No open reports in the returned page.")
        except (OSError, ValueError, KeyError, TypeError):
            await reply(interaction, "GitHub issue information is unavailable.")
    return bot

if __name__ == "__main__":
    token = os.environ["DISCORD_DIAGNOSTICS_TOKEN"]
    guild_id = int(os.environ["DISCORD_DIAGNOSTICS_GUILD_ID"])
    create_bot(guild_id).run(token, log_handler=None)
