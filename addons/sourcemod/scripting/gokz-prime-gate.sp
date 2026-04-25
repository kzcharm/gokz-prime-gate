#include <sourcemod>
#include <SteamWorks>
#include <autoexecconfig>
#include <gokz/core>
#include <gokz/global>

#pragma semicolon 1
#pragma newdecls required

#define APPID_CS_PRIME 624820
#define DB_NAME "gokz-prime-gate"
#define POINTS_RETRY_SECONDS 5.0

ConVar gCV_PointsThreshold;
ConVar gCV_WhitelistEnabled;
Database gH_Database;

bool gB_PendingPoints[MAXPLAYERS + 1];
bool gB_PointsRequestInFlight[MAXPLAYERS + 1];
int gI_NextModeToCheck[MAXPLAYERS + 1];
int gI_RequestedTeam[MAXPLAYERS + 1];
Handle gH_RetryTimer[MAXPLAYERS + 1];

public Plugin myinfo = 
{
	name = "GOKZ Prime Gate",
	author = "Cinyan10",
	description = "Kicks players without Prime; bypass for flag 'o' or high points",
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
		"Minimum points required in any mode to bypass Prime requirement",
		_, true, 0.0);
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
	if (!IsValidClient(client) || !gB_PendingPoints[client])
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
	if (!IsValidClient(client) || !gB_PendingPoints[client])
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
	if (IsValidClient(client) && gB_PendingPoints[client] && GetClientTeam(client) != CS_TEAM_SPECTATOR)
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

	char query[] = "CREATE TABLE IF NOT EXISTS passed_players (steamid64 TEXT PRIMARY KEY, name TEXT NOT NULL, prime INTEGER NOT NULL, points INTEGER NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL)";
	if (!SQL_FastQuery(gH_Database, query))
	{
		SQL_GetError(gH_Database, error, sizeof(error));
		SetFailState("[Prime-Gate] Failed to create passed_players table: %s", error);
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
		CheckPrimeStatus(client);
		return;
	}

	char query[256];
	gH_Database.Format(query, sizeof(query), "SELECT prime, points FROM passed_players WHERE steamid64 = '%s'", steamid64);
	DBResultSet results = SQL_Query(gH_Database, query);

	if (results == null)
	{
		char error[256];
		SQL_GetError(gH_Database, error, sizeof(error));
		LogError("[Prime-Gate] Cache lookup failed for %L: %s", client, error);
		CheckPrimeStatus(client);
		return;
	}

	if (!SQL_FetchRow(results))
	{
		delete results;
		CheckPrimeStatus(client);
		return;
	}

	bool prime = SQL_FetchInt(results, 0) != 0;
	int points = SQL_FetchInt(results, 1);
	delete results;

	if (prime)
	{
		PrintToServer("[Prime-Gate] Allowed %N (Cached Prime)", client);
		return;
	}

	if (points >= gCV_PointsThreshold.IntValue)
	{
		PrintToServer("[Prime-Gate] Allowed %N (Cached points: %d)", client, points);
		return;
	}

	PrintToServer("[Prime-Gate] Cached points for %N are below threshold (%d < %d); live-checking", client, points, gCV_PointsThreshold.IntValue);
	CheckPrimeStatus(client);
}

void CheckPrimeStatus(int client)
{
	EUserHasLicenseForAppResult res = SteamWorks_HasLicenseForApp(client, APPID_CS_PRIME);

	if (res == k_EUserHasLicenseResultHasLicense)
	{
		SavePassedPlayer(client, true, 0);
		PrintToServer("[Prime-Gate] Allowed %N (Prime)", client);
		return;
	}

	StartPointsValidation(client);
}

void StartPointsValidation(int client)
{
	if (!IsValidClient(client))
	{
		return;
	}

	gB_PendingPoints[client] = true;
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

	FailPointsValidation(client);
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
	if (!IsValidClient(client) || !gB_PendingPoints[client])
	{
		return Plugin_Stop;
	}

	gH_RetryTimer[client] = null;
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
	SavePassedPlayer(client, false, points);
	GOKZ_PrintToChat(client, true, "%t", "Prime Gate Points Check Passed", points);
	PrintToServer("[Prime-Gate] Allowed %N (No Prime but has %d points)", client, points);

	int requestedTeam = gI_RequestedTeam[client];
	ResetClientState(client);

	if (requestedTeam == CS_TEAM_T || requestedTeam == CS_TEAM_CT)
	{
		GOKZ_JoinTeam(client, requestedTeam, false);
	}
}

void FailPointsValidation(int client)
{
	int pointsThreshold = gCV_PointsThreshold.IntValue;
	ResetClientState(client);
	KickClient(client, "%T", "Kick Player Prime Required", client, pointsThreshold);
	PrintToServer("[Prime-Gate] Kicked %N (No Prime/Not enough points)", client);
}

void SavePassedPlayer(int client, bool prime, int points)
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
		"INSERT INTO passed_players (steamid64, name, prime, points, created_at, updated_at) VALUES ('%s', '%s', %d, %d, datetime('now'), datetime('now')) ON CONFLICT(steamid64) DO UPDATE SET name = excluded.name, prime = excluded.prime, points = excluded.points, updated_at = datetime('now')",
		steamid64, safeName, prime ? 1 : 0, points);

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
	gB_PointsRequestInFlight[client] = false;
	gI_NextModeToCheck[client] = Mode_Vanilla;
	gI_RequestedTeam[client] = CS_TEAM_NONE;
}
