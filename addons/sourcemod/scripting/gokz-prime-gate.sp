#include <sourcemod>
#include <SteamWorks>
#include <autoexecconfig>
#include <json>
#include <gokz/core>
#include <gokz/global>

#pragma semicolon 1
#pragma newdecls required

#define APPID_CS2 730
#define APPID_CSGO_STANDALONE 4465480
#define DB_NAME "gokz-prime-gate"
#define POINTS_RETRY_SECONDS 5.0

ConVar gCV_PointsThreshold;
ConVar gCV_PlaytimeThresholdHours;
ConVar gCV_SteamWebApiKey;
ConVar gCV_WhitelistEnabled;
Database gH_Database;

bool gB_PendingPoints[MAXPLAYERS + 1];
bool gB_PendingPlaytime[MAXPLAYERS + 1];
bool gB_PointsRequestInFlight[MAXPLAYERS + 1];
int gI_NextModeToCheck[MAXPLAYERS + 1];
int gI_RequestedTeam[MAXPLAYERS + 1];
Handle gH_RetryTimer[MAXPLAYERS + 1];

public Plugin myinfo = 
{
	name = "GOKZ Playtime Gate",
	author = "Cinyan10",
	description = "Kicks players without enough GOKZ points or CS playtime; bypass for flag 'o'",
	version = "1.3",
	url = ""
};

public void OnPluginStart()
{
	LoadTranslations("gokz-prime-gate.phrases");
	InitDatabase();

	AutoExecConfig_SetFile("gokz-prime-gate", "sourcemod/gokz");
	AutoExecConfig_SetCreateFile(true);

	gCV_PointsThreshold = AutoExecConfig_CreateConVar("gokz_prime_gate_points_threshold", "50000",
		"Minimum GOKZ rank points required in any mode to join",
		_, true, 0.0);
	gCV_PlaytimeThresholdHours = AutoExecConfig_CreateConVar("gokz_prime_gate_playtime_threshold_hours", "1000",
		"Minimum total CS2 + CS:GO playtime hours required to join after points fail",
		_, true, 0.0);
	gCV_SteamWebApiKey = AutoExecConfig_CreateConVar("gokz_prime_gate_steam_web_api_key", "",
		"Steam Web API key used to check public CS2 + CS:GO playtime after points fail");
	gCV_WhitelistEnabled = AutoExecConfig_CreateConVar("gokz_prime_gate_whitelist_enabled", "0",
		"Enable whitelist mode. When enabled, requires 'p' flag to join the server.",
		_, true, 0.0, true, 1.0);

	AutoExecConfig_ExecuteFile();
	AutoExecConfig_CleanFile();

	AddCommandListener(CommandJoinTeam, "jointeam");
	HookEvent("player_team", EventPlayerTeam, EventHookMode_Post);
}

public void OnClientPostAdminCheck(int client)
{
	if (IsFakeClient(client) || IsClientSourceTV(client))
	{
		return;
	}

	ResetClientState(client);

	if (!PassesWhitelist(client))
	{
		KickClient(client, "%T", "Kick Player Whitelist Required", client);
		PrintToServer("[Prime-Gate] Kicked %N (Not whitelisted)", client);
		return;
	}

	if (CheckCommandAccess(client, "prime_bypass", ADMFLAG_CUSTOM1))
	{
		PrintToServer("[Prime-Gate] Allowed %N (Admin bypass)", client);
		return;
	}

	CheckCachedPass(client);
}

public void OnClientDisconnect(int client)
{
	ResetClientState(client);
}

public Action CommandJoinTeam(int client, const char[] command, int argc)
{
	if (!IsValidClient(client) || !IsGatePending(client))
	{
		return Plugin_Continue;
	}

	char teamString[4];
	GetCmdArgString(teamString, sizeof(teamString));
	int team = StringToInt(teamString);

	if (team == CS_TEAM_T || team == CS_TEAM_CT)
	{
		gI_RequestedTeam[client] = team;
		GOKZ_PrintToChat(client, true, "%t", "Prime Gate Pending Team Blocked");
		return Plugin_Handled;
	}

	return Plugin_Continue;
}

public void EventPlayerTeam(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (!IsValidClient(client) || !IsGatePending(client))
	{
		return;
	}

	int team = event.GetInt("team");
	if (team == CS_TEAM_T || team == CS_TEAM_CT)
	{
		CreateTimer(0.0, TimerEnforcePendingSpectator, GetClientUserId(client), TIMER_FLAG_NO_MAPCHANGE);
	}
}

public Action TimerEnforcePendingSpectator(Handle timer, any userid)
{
	int client = GetClientOfUserId(userid);
	if (IsValidClient(client) && IsGatePending(client) && GetClientTeam(client) != CS_TEAM_SPECTATOR)
	{
		GOKZ_JoinTeam(client, CS_TEAM_SPECTATOR, false);
	}

	return Plugin_Stop;
}

void InitDatabase()
{
	char error[256];
	gH_Database = SQLite_UseDatabase(DB_NAME, error, sizeof(error));

	if (gH_Database == null)
	{
		SetFailState("[Prime-Gate] Could not open SQLite database '%s': %s", DB_NAME, error);
		return;
	}

	char query[] = "CREATE TABLE IF NOT EXISTS passed_players (steamid64 TEXT PRIMARY KEY, name TEXT NOT NULL, prime INTEGER NOT NULL DEFAULT 0, points INTEGER NOT NULL, playtime INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL, updated_at TEXT NOT NULL)";
	if (!SQL_FastQuery(gH_Database, query))
	{
		SQL_GetError(gH_Database, error, sizeof(error));
		SetFailState("[Prime-Gate] Failed to create passed_players table: %s", error);
	}

	char alterQuery[] = "ALTER TABLE passed_players ADD COLUMN playtime INTEGER NOT NULL DEFAULT 0";
	if (!SQL_FastQuery(gH_Database, alterQuery))
	{
		SQL_GetError(gH_Database, error, sizeof(error));
		if (StrContains(error, "duplicate column", false) == -1)
		{
			SetFailState("[Prime-Gate] Failed to migrate passed_players table: %s", error);
		}
	}

	char alterPrimeQuery[] = "ALTER TABLE passed_players ADD COLUMN prime INTEGER NOT NULL DEFAULT 0";
	if (!SQL_FastQuery(gH_Database, alterPrimeQuery))
	{
		SQL_GetError(gH_Database, error, sizeof(error));
		if (StrContains(error, "duplicate column", false) == -1)
		{
			SetFailState("[Prime-Gate] Failed to migrate passed_players legacy prime column: %s", error);
		}
	}
}

bool PassesWhitelist(int client)
{
	return !gCV_WhitelistEnabled.BoolValue || CheckCommandAccess(client, "whitelist_bypass", ADMFLAG_CUSTOM2);
}

void CheckCachedPass(int client)
{
	char steamid64[32];
	if (!GetClientAuthId(client, AuthId_SteamID64, steamid64, sizeof(steamid64)))
	{
		StartPointsValidation(client);
		return;
	}

	char query[256];
	gH_Database.Format(query, sizeof(query), "SELECT points, playtime FROM passed_players WHERE steamid64 = '%s'", steamid64);
	DBResultSet results = SQL_Query(gH_Database, query);

	if (results == null)
	{
		char error[256];
		SQL_GetError(gH_Database, error, sizeof(error));
		LogError("[Prime-Gate] Cache lookup failed for %L: %s", client, error);
		StartPointsValidation(client);
		return;
	}

	if (!SQL_FetchRow(results))
	{
		delete results;
		StartPointsValidation(client);
		return;
	}

	int points = SQL_FetchInt(results, 0);
	int playtime = SQL_FetchInt(results, 1);
	delete results;

	if (points >= gCV_PointsThreshold.IntValue)
	{
		PrintToServer("[Prime-Gate] Allowed %N (Cached points: %d)", client, points);
		return;
	}

	if (playtime >= GetPlaytimeThresholdMinutes())
	{
		PrintToServer("[Prime-Gate] Allowed %N (Cached playtime: %d minutes)", client, playtime);
		return;
	}

	PrintToServer("[Prime-Gate] Cached points/playtime for %N are below threshold (points %d < %d, playtime %d < %d); live-checking", client, points, gCV_PointsThreshold.IntValue, playtime, GetPlaytimeThresholdMinutes());
	StartPointsValidation(client);
}

void StartPointsValidation(int client)
{
	if (!IsValidClient(client))
	{
		return;
	}

	gB_PendingPoints[client] = true;
	gB_PendingPlaytime[client] = false;
	gB_PointsRequestInFlight[client] = false;
	gI_NextModeToCheck[client] = Mode_Vanilla;
	gI_RequestedTeam[client] = CS_TEAM_NONE;

	GOKZ_JoinTeam(client, CS_TEAM_SPECTATOR, false);
	GOKZ_PrintToChat(client, true, "%t", "Prime Gate Points Check Pending", gCV_PointsThreshold.IntValue);
	PrintToServer("[Prime-Gate] Holding %N in spectator for points validation", client);

	StartRetryTimer(client);
	ContinuePointsValidation(client);
}

void ContinuePointsValidation(int client)
{
	if (!IsValidClient(client) || !gB_PendingPoints[client] || gB_PointsRequestInFlight[client])
	{
		return;
	}

	if (!GlobalAPI_IsInit())
	{
		return;
	}

	int threshold = gCV_PointsThreshold.IntValue;
	while (gI_NextModeToCheck[client] <= Mode_KZTimer)
	{
		int mode = gI_NextModeToCheck[client];
		int points = GOKZ_GL_GetRankPoints(client, mode);

		if (points >= threshold)
		{
			PassPointsValidation(client, points);
			return;
		}

		if (points == -1)
		{
			gB_PointsRequestInFlight[client] = true;
			GOKZ_GL_UpdatePoints(client, mode);
			return;
		}

		gI_NextModeToCheck[client]++;
	}

	StartPlaytimeValidation(client);
}

public void GOKZ_GL_OnPointsUpdated(int client, int mode)
{
	if (!IsValidClient(client) || !gB_PendingPoints[client])
	{
		return;
	}

	if (mode != gI_NextModeToCheck[client])
	{
		return;
	}

	gB_PointsRequestInFlight[client] = false;

	int points = GOKZ_GL_GetRankPoints(client, mode);
	if (points >= gCV_PointsThreshold.IntValue)
	{
		PassPointsValidation(client, points);
		return;
	}

	gI_NextModeToCheck[client]++;
	ContinuePointsValidation(client);
}

public Action TimerRetryPointsCheck(Handle timer, any userid)
{
	int client = GetClientOfUserId(userid);
	if (!IsValidClient(client))
	{
		return Plugin_Stop;
	}

	gH_RetryTimer[client] = null;
	if (!gB_PendingPoints[client])
	{
		return Plugin_Stop;
	}

	gB_PointsRequestInFlight[client] = false;
	GOKZ_PrintToChat(client, true, "%t", "Prime Gate Points Check Slow");
	PrintToServer("[Prime-Gate] Retrying points validation for %N", client);

	ContinuePointsValidation(client);

	if (gB_PendingPoints[client])
	{
		StartRetryTimer(client);
	}

	return Plugin_Stop;
}

void PassPointsValidation(int client, int points)
{
	SavePassedPlayer(client, points, 0);
	GOKZ_PrintToChat(client, true, "%t", "Prime Gate Points Check Passed", points);
	PrintToServer("[Prime-Gate] Allowed %N (Has %d GOKZ points)", client, points);

	int requestedTeam = gI_RequestedTeam[client];
	ResetClientState(client);

	if (requestedTeam == CS_TEAM_T || requestedTeam == CS_TEAM_CT)
	{
		GOKZ_JoinTeam(client, requestedTeam, false);
	}
}

void StartPlaytimeValidation(int client)
{
	if (!IsValidClient(client))
	{
		return;
	}

	gB_PendingPoints[client] = false;
	gB_PendingPlaytime[client] = true;
	gB_PointsRequestInFlight[client] = false;
	StopRetryTimer(client);
	GOKZ_JoinTeam(client, CS_TEAM_SPECTATOR, false);
	GOKZ_PrintToChat(client, true, "%t", "Prime Gate Playtime Check Pending", gCV_PlaytimeThresholdHours.IntValue);
	PrintToServer("[Prime-Gate] Holding %N in spectator for playtime validation", client);

	char apiKey[128];
	gCV_SteamWebApiKey.GetString(apiKey, sizeof(apiKey));
	if (apiKey[0] == '\0')
	{
		LogError("[Prime-Gate] Cannot validate playtime for %L: gokz_prime_gate_steam_web_api_key is empty", client);
		FailPlaytimeValidation(client);
		return;
	}

	char steamid64[32];
	if (!GetClientAuthId(client, AuthId_SteamID64, steamid64, sizeof(steamid64)))
	{
		LogError("[Prime-Gate] Cannot validate playtime for %L: SteamID64 unavailable", client);
		FailPlaytimeValidation(client);
		return;
	}

	char url[512];
	FormatEx(url, sizeof(url),
		"https://api.steampowered.com/IPlayerService/GetOwnedGames/v1/?key=%s&steamid=%s&include_appinfo=0&include_played_free_games=1&appids_filter[0]=%d&appids_filter[1]=%d",
		apiKey,
		steamid64,
		APPID_CS2,
		APPID_CSGO_STANDALONE);

	Handle request = SteamWorks_CreateHTTPRequest(k_EHTTPMethodGET, url);
	if (request == null)
	{
		LogError("[Prime-Gate] Cannot validate playtime for %L: failed to create Steam Web API request", client);
		FailPlaytimeValidation(client);
		return;
	}

	SteamWorks_SetHTTPRequestContextValue(request, GetClientUserId(client));
	SteamWorks_SetHTTPRequestNetworkActivityTimeout(request, 10);
	SteamWorks_SetHTTPCallbacks(request, OnPlaytimeHTTPComplete);

	if (!SteamWorks_SendHTTPRequest(request))
	{
		CloseHandle(request);
		LogError("[Prime-Gate] Cannot validate playtime for %L: failed to send Steam Web API request", client);
		FailPlaytimeValidation(client);
	}
}

public void OnPlaytimeHTTPComplete(Handle request, bool failure, bool requestSuccessful, EHTTPStatusCode statusCode, any userid)
{
	int client = GetClientOfUserId(userid);
	if (!IsValidClient(client) || !gB_PendingPlaytime[client])
	{
		CloseHandle(request);
		return;
	}

	if (failure || !requestSuccessful)
	{
		CloseHandle(request);
		LogError("[Prime-Gate] Playtime request failed for %L: failure=%d request_successful=%d status=%d", client, failure, requestSuccessful, statusCode);
		FailPlaytimeValidation(client);
		return;
	}

	if (statusCode != k_EHTTPStatusCode200OK)
	{
		CloseHandle(request);
		LogError("[Prime-Gate] Playtime request returned HTTP status %d for %L", statusCode, client);
		FailPlaytimeValidation(client);
		return;
	}

	if (!SteamWorks_GetHTTPResponseBodyCallback(request, OnPlaytimeHTTPBody, userid))
	{
		CloseHandle(request);
		LogError("[Prime-Gate] Failed to read playtime response body for %L", client);
		FailPlaytimeValidation(client);
		return;
	}

	CloseHandle(request);
}

public void OnPlaytimeHTTPBody(const char[] body, any userid)
{
	int client = GetClientOfUserId(userid);
	if (!IsValidClient(client) || !gB_PendingPlaytime[client])
	{
		return;
	}

	int playtime = ParsePlaytimeMinutes(body);
	if (playtime < 0)
	{
		LogError("[Prime-Gate] Playtime unavailable/private for %L: %s", client, body);
		FailPlaytimeValidation(client);
		return;
	}

	if (playtime >= GetPlaytimeThresholdMinutes())
	{
		PassPlaytimeValidation(client, playtime);
		return;
	}

	PrintToServer("[Prime-Gate] Playtime for %N is below threshold (%d < %d minutes)", client, playtime, GetPlaytimeThresholdMinutes());
	FailPlaytimeValidation(client, playtime);
}

int ParsePlaytimeMinutes(const char[] body)
{
	JSON_Object root = json_decode(body);
	if (root == null)
	{
		return -1;
	}

	JSON_Object response = root.GetObject("response");
	if (response == null)
	{
		delete root;
		return -1;
	}

	JSON_Object games = response.GetObject("games");
	if (games == null)
	{
		delete root;
		return -1;
	}

	int totalMinutes = 0;
	for (int i = 0; i < games.Length; i++)
	{
		JSON_Object game = games.GetObjectIndexed(i);
		if (game == null)
		{
			continue;
		}

		int appid = game.GetInt("appid");
		if (appid == APPID_CS2 || appid == APPID_CSGO_STANDALONE)
		{
			totalMinutes += game.GetInt("playtime_forever");
		}
	}

	delete root;
	return totalMinutes;
}

void PassPlaytimeValidation(int client, int playtime)
{
	SavePassedPlayer(client, 0, playtime);
	GOKZ_PrintToChat(client, true, "%t", "Prime Gate Playtime Check Passed", playtime / 60);
	PrintToServer("[Prime-Gate] Allowed %N (Has %d minutes CS2 + CS:GO playtime)", client, playtime);

	int requestedTeam = gI_RequestedTeam[client];
	ResetClientState(client);

	if (requestedTeam == CS_TEAM_T || requestedTeam == CS_TEAM_CT)
	{
		GOKZ_JoinTeam(client, requestedTeam, false);
	}
}

void FailPlaytimeValidation(int client, int playtime = -1)
{
	int pointsThreshold = gCV_PointsThreshold.IntValue;
	int playtimeThresholdHours = gCV_PlaytimeThresholdHours.IntValue;
	ResetClientState(client);
	if (playtime >= 0)
	{
		KickClient(client, "%T", "Kick Player Required With Playtime", client, pointsThreshold, playtimeThresholdHours, playtime / 60);
	}
	else
	{
		KickClient(client, "%T", "Kick Player Required", client, pointsThreshold, playtimeThresholdHours);
	}
	PrintToServer("[Prime-Gate] Kicked %N (Not enough points/playtime)", client);
}

void SavePassedPlayer(int client, int points, int playtime)
{
	char steamid64[32];
	if (!GetClientAuthId(client, AuthId_SteamID64, steamid64, sizeof(steamid64)))
	{
		return;
	}

	char name[MAX_NAME_LENGTH];
	GetClientName(client, name, sizeof(name));

	char safeName[2 * MAX_NAME_LENGTH + 1];
	SQL_EscapeString(gH_Database, name, safeName, sizeof(safeName));

	char query[1024];
	FormatEx(query, sizeof(query),
		"INSERT INTO passed_players (steamid64, name, prime, points, playtime, created_at, updated_at) VALUES ('%s', '%s', 0, %d, %d, datetime('now'), datetime('now')) ON CONFLICT(steamid64) DO UPDATE SET name = excluded.name, points = excluded.points, playtime = excluded.playtime, updated_at = datetime('now')",
		steamid64, safeName, points, playtime);

	gH_Database.Query(OnPassedPlayerWritten, query, GetClientUserId(client), DBPrio_High);
}

public void OnPassedPlayerWritten(Database db, DBResultSet results, const char[] error, any userid)
{
	if (results != null)
	{
		return;
	}

	int client = GetClientOfUserId(userid);
	if (client > 0)
	{
		LogError("[Prime-Gate] Failed to persist pass cache for %L: %s", client, error);
	}
	else
	{
		LogError("[Prime-Gate] Failed to persist pass cache: %s", error);
	}
}

void StartRetryTimer(int client)
{
	StopRetryTimer(client);
	gH_RetryTimer[client] = CreateTimer(POINTS_RETRY_SECONDS, TimerRetryPointsCheck, GetClientUserId(client), TIMER_FLAG_NO_MAPCHANGE);
}

void StopRetryTimer(int client)
{
	if (gH_RetryTimer[client] != null)
	{
		KillTimer(gH_RetryTimer[client]);
		gH_RetryTimer[client] = null;
	}
}

void ResetClientState(int client)
{
	StopRetryTimer(client);
	gB_PendingPoints[client] = false;
	gB_PendingPlaytime[client] = false;
	gB_PointsRequestInFlight[client] = false;
	gI_NextModeToCheck[client] = Mode_Vanilla;
	gI_RequestedTeam[client] = CS_TEAM_NONE;
}

bool IsGatePending(int client)
{
	return gB_PendingPoints[client] || gB_PendingPlaytime[client];
}

int GetPlaytimeThresholdMinutes()
{
	return gCV_PlaytimeThresholdHours.IntValue * 60;
}
