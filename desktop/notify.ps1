$null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
$null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom, ContentType = WindowsRuntime]
$x = New-Object Windows.Data.Xml.Dom.XmlDocument
$scenario = if ($env:NOMINAL_STAY) { ' scenario="reminder"' } else { '' }
$button = if ($env:NOMINAL_STAY) { '<actions><action activationType="system" arguments="dismiss" content="OK"/></actions>' } else { '' }
$x.LoadXml("<toast$scenario><visual><binding template=`"ToastGeneric`"><text/><text/></binding></visual>$button</toast>")
$t = $x.GetElementsByTagName('text')
$null = $t.Item(0).AppendChild($x.CreateTextNode($env:NOMINAL_TITLE))
$null = $t.Item(1).AppendChild($x.CreateTextNode($env:NOMINAL_TEXT))
$app = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($app).Show((New-Object Windows.UI.Notifications.ToastNotification $x))
