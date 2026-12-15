package main

import (
	"maunium.net/go/mautrix/bridgev2"

	discord "go.mau.fi/mautrix-discord/pkg/connector"
	instagram "go.mau.fi/mautrix-meta/pkg/igconnector"
	signal "go.mau.fi/mautrix-signal/pkg/connector"
	slack "go.mau.fi/mautrix-slack/pkg/connector"
	telegram "go.mau.fi/mautrix-telegram/pkg/connector"
	whatsapp "go.mau.fi/mautrix-whatsapp/pkg/connector"

	"superchat/core/service"
)

// networks are the chat networks the core runs, each backed by a Beeper bridge connector.
// The ID is stable: it names the bridge database and prefixes room and user IDs.
var networks = []service.NetworkDef{
	{"telegram", func() bridgev2.NetworkConnector { return &telegram.TelegramConnector{} }},
	{"whatsapp", func() bridgev2.NetworkConnector { return &whatsapp.WhatsAppConnector{} }},
	{"signal", func() bridgev2.NetworkConnector { return &signal.SignalConnector{} }},
	{"slack", func() bridgev2.NetworkConnector { return &slack.SlackConnector{} }},
	{"instagram", func() bridgev2.NetworkConnector { return &instagram.IGConnector{} }},
	{"discord", func() bridgev2.NetworkConnector { return &discord.DiscordConnector{} }},
}
