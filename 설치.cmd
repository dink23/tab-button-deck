@echo off
title 탭버튼판 설치
cd /d "%~dp0"
echo.
echo  ===== 탭버튼판 설치 =====
echo.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools.ps1" -Action install
echo.
echo  ----- 이제 탭에서 할 일 -----
echo   1. 탭을 USB 케이블로 이 컴퓨터에 연결합니다.
echo   2. 탭에 "USB 디버깅을 허용하시겠습니까?"가 뜨면
echo      [이 컴퓨터에서 항상 허용]에 체크하고 [허용]을 누릅니다.
echo   3. 탭의 크롬에서 http://localhost:8765 를 엽니다.
echo   4. 크롬 메뉴(점 3개) - [홈 화면에 추가]를 누르면 앱처럼 쓸 수 있습니다.
echo.
echo  자세한 내용은 사용안내.txt 를 보세요.
echo.
pause
