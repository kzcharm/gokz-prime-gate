#include <sourcemod>
#include <SteamWorks>
#include <autoexecconfig>
#include <gokz/core>
#include <gokz/global>

#pragma semicolon 1
#pragma newdecls required

#define APPID_CS_PRIME 624820

ConVar gCV_PointsThreshold;
ConVar gCV_WhitelistEnabled;
bool gB_WaitingForPoints[MAXPLAYERS + 1];
int gI_PointsModesChecked[MAXPLAYERS + 1];

public Plugin myinfo = 
{
    name = "GOKZ Prime Gate",
    author = "Cinyan10",
    description = "Kicks players without Prime; bypass for flag 'o' or high points",
    version = "1.2",
    url = ""
};

public void OnPluginStart()
{
    LoadTranslations("gokz-prime-gate.phrases");
    
    AutoExecConfig_SetFile("gokz-prime-gate", "sourcemod/gokz");
    AutoExecConfig_SetCreateFile(true);
    
    gCV_PointsThreshold = AutoExecConfig_CreateConVar("gokz_prime_gate_points_threshold", "50000", 
        "Minimum points required in any mode to bypass Prime requirement", 
        _, true, 0.0);
    
    AutoExecConfig_ExecuteFile();
    AutoExecConfig_CleanFile();
    
    // Create whitelist convar separately so it's not auto-executed (set per instance)
    gCV_WhitelistEnabled = CreateConVar("gokz_prime_gate_whitelist_enabled", "0", 
        "Enable whitelist mode. When enabled, requires 'p' flag to join the server.", 
        _, true, 0.0, true, 1.0);
}

public void OnClientPostAdminCheck(int client)
{
    // Skip bots and SourceTV
    if (IsFakeClient(client) || IsClientSourceTV(client))
    {
        return;
    }

    // Whitelist check: If enabled, require 'p' flag (ADMFLAG_CUSTOM2)
    if (gCV_WhitelistEnabled.BoolValue)
    {
        if (!CheckCommandAccess(client, "whitelist_bypass", ADMFLAG_CUSTOM2))
        {
            KickClient(client, "%T", "Kick Player Whitelist Required", client);
            PrintToServer("[Prime-Gate] Kicked %N (Not whitelisted)", client);
            return;
        }
    }

    // Bypass check: Flag 'o' (ADMFLAG_CUSTOM1)
    if (CheckCommandAccess(client, "prime_bypass", ADMFLAG_CUSTOM1))
    {
        return;
    }

    CheckPrimeStatus(client);
}

void CheckPrimeStatus(int client)
{
    EUserHasLicenseForAppResult res = SteamWorks_HasLicenseForApp(client, APPID_CS_PRIME);

    if (res == k_EUserHasLicenseResultHasLicense)
    {
        // Player has Prime, allow them
        return;
    }

    // Player doesn't have Prime, check points
    CheckPlayerPoints(client);
}

void CheckPlayerPoints(int client)
{
    // Check if Global API is available
    if (!GlobalAPI_IsInit())
    {
        // If Global API is not initialized, kick them (no Prime, no API)
        int pointsThreshold = gCV_PointsThreshold.IntValue;
        KickClient(client, "%T", "Kick Player Prime Required", client, pointsThreshold);
        PrintToServer("[Prime-Gate] Kicked %N (No Prime/No Global API)", client);
        return;
    }

    // Check points for all 3 modes
    bool allModesChecked = true;
    bool hasEnoughPoints = false;
    int pointsThreshold = gCV_PointsThreshold.IntValue;

    for (int mode = Mode_Vanilla; mode <= Mode_KZTimer; mode++)
    {
        int points = GOKZ_GL_GetRankPoints(client, mode);
        
        if (points == -1)
        {
            // Points not loaded yet, need to fetch
            allModesChecked = false;
            if (!gB_WaitingForPoints[client])
            {
                gB_WaitingForPoints[client] = true;
                gI_PointsModesChecked[client] = 0;
                // Fetch points for all 3 modes
                for (int m = Mode_Vanilla; m <= Mode_KZTimer; m++)
                {
                    GOKZ_GL_UpdatePoints(client, m);
                }
            }
        }
        else
        {
            // Points are loaded (could be 0 or positive)
            if (points >= pointsThreshold)
            {
                // Player has enough points in this mode
                hasEnoughPoints = true;
            }
        }
    }

    if (allModesChecked)
    {
        // All points are loaded, make decision
        EvaluatePointsResult(client, hasEnoughPoints, pointsThreshold);
    }
    // If not all modes checked, we'll wait for the callback
}

void EvaluatePointsResult(int client, bool hasEnoughPoints, int pointsThreshold)
{
    if (hasEnoughPoints)
    {
        // Player has enough points, allow them
        PrintToServer("[Prime-Gate] Allowed %N (No Prime but has enough points)", client);
    }
    else
    {
        // Player doesn't have enough points, kick them
        KickClient(client, "%T", "Kick Player Prime Required", client, pointsThreshold);
        PrintToServer("[Prime-Gate] Kicked %N (No Prime/Not enough points)", client);
    }
    gB_WaitingForPoints[client] = false;
}

public void GOKZ_GL_OnPointsUpdated(int client, int mode)
{
    if (!gB_WaitingForPoints[client] || !IsValidClient(client))
    {
        return;
    }

    // Only track the 3 main modes we care about
    if (mode < Mode_Vanilla || mode > Mode_KZTimer)
    {
        return;
    }

    // Mark this mode as checked
    gI_PointsModesChecked[client] |= (1 << mode);

    // Check if all 3 modes are checked
    int allModesMask = (1 << Mode_Vanilla) | (1 << Mode_SimpleKZ) | (1 << Mode_KZTimer);
    
    if ((gI_PointsModesChecked[client] & allModesMask) == allModesMask)
    {
        // All modes checked, evaluate points
        int pointsThreshold = gCV_PointsThreshold.IntValue;
        bool hasEnoughPoints = false;

        // Check points for all 3 modes
        for (int m = Mode_Vanilla; m <= Mode_KZTimer; m++)
        {
            int points = GOKZ_GL_GetRankPoints(client, m);
            if (points >= pointsThreshold)
            {
                hasEnoughPoints = true;
                break;
            }
        }

        EvaluatePointsResult(client, hasEnoughPoints, pointsThreshold);
    }
}

public void OnClientDisconnect(int client)
{
    gB_WaitingForPoints[client] = false;
    gI_PointsModesChecked[client] = 0;
}
